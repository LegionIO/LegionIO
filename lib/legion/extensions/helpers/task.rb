# frozen_string_literal: true

require_relative 'base'
require_relative 'logger'
require 'legion/transport'
require 'legion/transport/messages/dynamic'
require 'legion/transport/messages/task_update'
require 'legion/transport/messages/task_log'
require 'legion/runner/status'

module Legion
  module Extensions
    module Helpers
      module Task
        include Legion::Extensions::Helpers::Base
        include Legion::Extensions::Helpers::Logger

        def generate_task_log(task_id:, function:, runner_class: to_s, **payload)
          begin
            if Legion::Settings[:data][:connected]
              runner_id = Legion::Data::Model::Runner[namespace: runner_class].values[:id]
              function_id = Legion::Data::Model::Function.where(runner_id: runner_id, name: function).first.values[:id]
              return true if Legion::Data::Model::TaskLog.insert(task_id: task_id, function_id: function_id, entry: Legion::JSON.dump(payload))
            end
          rescue StandardError => e
            handle_exception(e, level: :warn)
          end
          Legion::Transport::Messages::TaskLog.new(task_id: task_id, runner_class: runner_class, function: function, entry: payload).publish
        end

        def task_update(task_id, status, use_database: true, **opts)
          return if task_id.nil? || status.nil?

          context = Legion::Context.current_task_context || {}
          fields = opts.slice(:results, :payload, :function_args, :tenant_id, :attempt_id)
          token = opts[:execution_token] || context[:execution_token]
          if token
            %i[tenant_id attempt_id].each { |field| fields[field] ||= context[field] }
            function_id = opts[:function_id] || context[:function_id]
            fields[:function_id] = function_id if function_id
            fields[:token] = token
          end
          fields.delete(:results) if [opts, fields[:results]].grep(Hash).any? { |entry| Legion::TaskOutcomeObserver.private_outcome?(payload: entry) }
          unless use_database && Legion::Settings[:data][:connected]
            return Legion::Transport::Messages::TaskUpdate.new(task_id: task_id, status: status, **fields).publish
          end

          update = Legion::Runner::Status.update_db(task_id: task_id, status: status, **fields)
          update.is_a?(Legion::Data::Model::Task) || update
        end

        def generate_task_id(function_id:, status: 'task.queued', **opts)
          insert = { status: status, function_id: function_id }
          unless opts[:delay].nil?
            delay = Float(opts[:delay])
            raise ArgumentError, 'task delay must be finite and nonnegative' unless delay.finite? && delay >= 0

            # Tasker measures whole seconds from creation. Never dispatch a fractional delay early.
            insert[:task_delay] = delay.ceil
          end
          insert[:payload] = Legion::JSON.dump(opts[:payload]) if opts.key? :payload
          insert[:function_args] = Legion::JSON.dump(opts[:args]) if opts.key? :args
          %i[master_id parent_id relationship_id task_id].each do |column|
            insert[column] = opts[column] if opts.key? column
          end

          { success: true, task_id: Legion::Data::Model::Task.insert(insert), **insert }
        end

        private

        def enqueue_registered_task(target:, args:, delay:, **)
          require 'legion/runner'

          extension = target.fetch(:extension).values
          runner = target.fetch(:runner).values
          function = target.fetch(:function).values
          binding = Legion::Runner.declared_entry_binding(runner_class: runner[:namespace], function: function[:name])
          if binding.is_a?(Hash) && binding[:required] == true
            return { error: 'Native managed submission is unavailable', reason: :managed_admission_unavailable }
          end
          return { error: 'Task target is inactive' } unless extension[:active] && runner[:active] && function[:active]
          return { error: 'Function is local only' } unless function[:remote_invocable]
          return { error: 'Task delay must be finite and nonnegative' } unless delay.finite? && delay >= 0

          prefix = runner[:routing_key]
          prefix = "#{extension[:exchange]}.#{runner[:queue]}" if prefix.to_s.strip.empty?
          routing_key = "#{prefix}.#{function[:name]}"
          task = generate_task_id(function_id: function[:id], status: delay.positive? ? 'task.delayed' : 'task.queued', args: args, delay: delay)
          task_id = task.fetch(:task_id)
          return { task_id: task_id, status: 'delayed', delay: task[:task_delay] } if delay.positive?

          accepted = false
          begin
            result = Legion::Transport::Messages::Dynamic.new(
              task_id: task_id, function_id: function[:id], function: function[:name], args: args,
              runner_class: runner[:namespace], runner_routing_key: routing_key, routing_key: routing_key,
              publisher_confirm: true, mandatory: true, return_result: true, spool: false
            ).publish
            # Older Transport versions return nil after a successful publish.
            accepted = result.nil? || result == true || (result.is_a?(Hash) && result[:accepted] == true && result[:status] == :accepted)
          ensure
            Legion::Runner::Status.fail_queued_publication(task_id: task_id) unless accepted
          end
          return { error: "Task #{task_id} publication was rejected" } unless accepted

          { task_id: task_id, status: 'queued', routing_key: routing_key }
        end
      end
    end
  end
end
