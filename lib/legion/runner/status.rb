# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'legion/task_outcome_observer'
require 'sequel'
require 'timeout'

module Legion
  module Runner
    module Status
      extend Legion::Logging::Helper

      def self.update(task_id:, status: 'task.completed', **)
        log.debug "[Status] transition task_id=#{task_id} -> #{status}"
        return if status.nil?

        if Legion::Settings[:data][:connected]
          update_db(task_id: task_id, status: status, **)
        else
          update_rmq(task_id: task_id, status: status, **)
        end
      end

      def self.update_rmq(task_id:, status: 'task.completed', **)
        return if status.nil?

        # Explicit begin so `retry` re-runs only the publish — a method-level
        # retry would re-execute `retries = 0` and loop forever (#267).
        retries = 0
        begin
          Legion::Transport::Messages::TaskUpdate.new(task_id: task_id, status: status, **).publish
        rescue StandardError => e
          retries += 1
          Legion::Logging.log_exception(e, level: :fatal, payload_summary: "[Status] update_rmq failed (attempt #{retries}/3)", component_type: :runner)
          retry if retries < 3
          raise
        end
      end

      def self.update_db(task_id:, status: 'task.completed', **opts)
        return if status.nil?

        task = Legion::Data::Model::Task[task_id]
        return update_rmq(task_id: task_id, status: status, **opts) unless task

        changes = { status: status }
        result = opts[:results]
        changes[:results] = Legion::JSON.dump(result) if result.is_a?(Hash) && !Legion::TaskOutcomeObserver.private_outcome?(payload: result)
        task.update(changes)
      rescue Sequel::Error, IOError, SystemCallError, Timeout::Error => e
        handle_exception(e, level: :warn, operation: :update_task_status, task_id: task_id)
        update_rmq(task_id: task_id, status: status, **opts)
      end

      def self.generate_task_id(runner_class:, function:, status: 'task.queued', **opts)
        Legion::Logging.debug "[Status] generate_task_id: #{runner_class}##{function} status=#{status}"
        return nil unless Legion::Settings[:data][:connected]

        runner = Legion::Data::Model::Runner.where(namespace: runner_class.to_s).first
        return nil if runner.nil?

        function = Legion::Data::Model::Function.where(runner_id: runner.values[:id], name: function.to_s).first
        return nil if function.nil?

        insert = { status: status, function_id: function.values[:id] }
        insert[:parent_id] = opts[:task_id] if opts.key? :task_id
        insert[:master_id] = opts[:task_id] if opts.key? :task_id
        insert[:payload] = Legion::JSON.dump(opts[:payload]) if opts.key? :payload

        %i[function_args master_id parent_id relationship_id].each do |column|
          next unless opts.key? column

          insert[column] = opts[column].is_a?(Hash) ? Legion::JSON.dump(opts[column]) : opts[column]
        end

        { success: true, task_id: Legion::Data::Model::Task.insert(insert), **insert }
      rescue StandardError => e
        Legion::Logging.log_exception(e, component_type: :runner)
        raise(e)
      end
    end
  end
end
