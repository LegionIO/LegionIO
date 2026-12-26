# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'legion/service/settings'
require 'legion/task_outcome_observer'
require 'legion/transport/task/protocol'
require 'sequel'
require 'timeout'

module Legion
  module Runner
    module Status
      extend Legion::Logging::Helper
      extend Legion::Transport::Task::Protocol::Helper

      def self.stopped_status(task_id:, **)
        return if task_id.nil? || !Legion::Settings[:data][:connected]

        task = Legion::Data::Model::Task[task_id]
        stop_reason(task: task, **) if task
      end

      def self.stop_reason(task:, token: nil, tenant_id: nil, attempt_id: nil, **)
        return 'task.cancelled' if task[:cancelled_at]
        return 'task.skipped' if task.values.key?(:execution_token) && task[:execution_token] != token
        return 'task.skipped' if task[:attempt_id] && task[:attempt_id].to_s != attempt_id.to_s
        return 'task.skipped' if task[:tenant_id] && tenant_id && task[:tenant_id] != tenant_id
        return unless task_terminal_status?(status: task[:status])

        # A duplicate delivery did not perform the previously completed work.
        %w[task.completed complete completed].include?(task[:status]) ? 'task.skipped' : task[:status]
      end
      private_class_method :stop_reason

      def self.update(task_id:, status: 'task.completed', **)
        log.debug "[Status] transition task_id=#{task_id} -> #{status}"
        return if status.nil?

        if Legion::Settings[:data][:connected]
          update_db(task_id: task_id, status: status, **)
        else
          update_rmq(task_id: task_id, status: status, **)
        end
      end

      def self.update_rmq(task_id:, status: 'task.completed', skip_if_queued: false, **opts)
        return if status.nil?
        # A plain TaskUpdate cannot prove the queued precondition.
        return { changed: false, status: 'task.skipped' } if status == 'task.skipped' && skip_if_queued == true

        message = Legion::Transport::Messages::TaskUpdate.new(task_id: task_id, status: status, **opts)
        publish_task_message(message: message, task_id: task_id, confirmed: opts.key?(:runner_outcome))
      end

      def self.publish_task_message(message:, task_id:, confirmed:, **)
        attempts = Legion::Settings[:transport].fetch(:task_update_attempts)
        raise ArgumentError, 'transport.task_update_attempts must be a positive integer' unless attempts.is_a?(Integer) && attempts.positive?

        attempts.times do |index|
          # A runner can issue a dependent check only after a successful handoff.
          # Preserve the plain publisher's return contract for existing helpers.
          return confirmed ? message.publish! : message.publish
        rescue Legion::Transport::PublishRejected, Legion::Transport::PoolClosed, Legion::Transport::PoolTimeout,
               Legion::Transport::ClusterUnavailable, IOError, SystemCallError, Timeout::Error => e
          raise if index + 1 == attempts
          raise if e.is_a?(Legion::Transport::PublishRejected) && e.result[:status] == :spooled

          handle_exception(e, level: :warn, operation: :publish_task_update, task_id: task_id, message_type: message.class.name, attempt: index + 1)
        end
      end

      def self.update_db(task_id:, status: 'task.completed', **)
        return if status.nil?

        begin
          task = Legion::Data::Model::Task[task_id]
          return write_status(task: task, status: status, **) if task
        rescue Sequel::Error, IOError, SystemCallError, Timeout::Error => e
          raise if Legion::Data::Model::Task.db.in_transaction?

          handle_exception(e, level: :warn, operation: :update_task_status, task_id: task_id)
        end
        # Never publish from a transaction which could still roll back.
        return { changed: false, status: 'task.skipped' } if Legion::Data::Model::Task.db.in_transaction?

        update_rmq(task_id: task_id, status: status, **)
      end

      def self.write_status(task:, status:, token: nil, **opts)
        scope = { token: token, tenant_id: opts[:tenant_id], attempt_id: opts[:attempt_id] || opts.dig(:runner_outcome, :attempt_id) }
        stopped = stop_reason(task: task, **scope)
        return { changed: false, status: stopped } if stopped

        if status == 'task.skipped' && opts[:skip_if_queued] == true
          return { changed: false, status: 'task.skipped' } unless task[:tenant_id] == scope[:tenant_id]
          return { changed: false, status: task[:status] } unless task[:status] == 'task.queued'
        end

        changes = opts.slice(:payload, :function_args)
        result = opts[:results]
        changes[:results] = result if result.is_a?(Hash) && !Legion::TaskOutcomeObserver.private_outcome?(payload: result)
        changes.transform_values! { |value| value.is_a?(String) ? value : Legion::JSON.dump(value) }
        changes[:status] = status
        selected = task.values.slice(:id, :status, :cancelled_at, :execution_token, :attempt_id, :tenant_id, :function_id)
        unless Legion::Data::Model::Task.where(selected).update(changes).positive?
          current = Legion::Data::Model::Task[task[:id]]
          reason = current ? stop_reason(task: current, **scope) : nil
          return { changed: false, status: reason || 'task.skipped' }
        end

        task.values.merge!(changes)
        task
      end
      private_class_method :write_status

      def self.generate_task_id(runner_class:, function:, status: 'task.queued', **opts)
        log.debug "[Status] generate_task_id: #{runner_class}##{function} status=#{status}"
        return nil unless Legion::Settings[:data][:connected]

        runner = Legion::Data::Model::Runner.where(namespace: runner_class.to_s).first
        return nil if runner.nil?

        function = Legion::Data::Model::Function.where(runner_id: runner.values[:id], name: function.to_s).first
        return nil if function.nil?

        insert = { status: status, function_id: function.values[:id] }
        insert[:tenant_id] = opts[:tenant_id] unless opts[:tenant_id].nil?
        insert[:parent_id] = opts[:task_id] if opts.key? :task_id
        insert[:master_id] = opts[:task_id] if opts.key? :task_id
        insert[:payload] = Legion::JSON.dump(opts[:payload]) if opts.key? :payload

        %i[function_args master_id parent_id relationship_id].each do |column|
          next unless opts.key? column

          insert[column] = opts[column].is_a?(Hash) ? Legion::JSON.dump(opts[column]) : opts[column]
        end

        { success: true, task_id: Legion::Data::Model::Task.insert(insert), **insert }
      end
    end
  end
end
