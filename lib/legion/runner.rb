# frozen_string_literal: true

require 'English'
require 'legion/exception'
require 'legion/runner/outcome'
require 'legion/task_outcome_observer'
require_relative 'runner/log'
require_relative 'runner/status'
require_relative 'context'
require 'legion/transport'
require 'legion/transport/messages/check_subtask'

module Legion
  module Runner
    def self.run(runner_class:, function:, task_id: nil, args: nil, check_subtask: true, generate_task: true, parent_id: nil, master_id: nil, catch_exceptions: false, **opts) # rubocop:disable Layout/LineLength, Metrics/ParameterLists
      started_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      lex_tag = derive_lex_tag(runner_class)
      rlog = runner_logger(lex_tag)
      status = 'task.exception'
      result = nil
      task_context = opts.merge(task_id: task_id, parent_id: parent_id, master_id: master_id, function: function, runner_class: runner_class)
      restricted = [opts, args].any? { |input| input.is_a?(Hash) && Legion::TaskOutcomeObserver.private_outcome?(payload: input) }
      begin
        rlog.info "[Runner] start: #{runner_class}##{function} task_id=#{task_id}"
        runner_class = Kernel.const_get(runner_class) if runner_class.is_a? String
        task_context[:runner_class] = runner_class.to_s

        if task_id.nil? && generate_task
          task_id = Legion::Runner::Status.generate_task_id(
            function: function,
            runner_class: runner_class,
            parent_id: parent_id, master_id: master_id, task_id: task_id, **opts
          )&.dig(:task_id)
          task_context[:task_id] = task_id
        end

        args = opts if args.nil?
        args[:task_id] = task_id unless task_id.nil?
        args[:master_id] = master_id unless master_id.nil?
        args[:parent_id] = parent_id unless parent_id.nil?

        raise 'No Function defined' if function.nil?

        result = Legion::Context.with_task_context(task_context) do
          if runner_class.respond_to?(:with_log_context)
            runner_class.with_log_context(function) { runner_class.send(function, **args) }
          else
            runner_class.send(function, **args)
          end
        end
        status = Legion::Runner::Outcome.status(result: result)
      rescue Legion::Exception::HandledTask => e
        rlog.debug "[Runner] HandledTask raised in #{runner_class}##{function}: #{e.message}"
        result = { success: false, status: status, error: { class: e.class.name, message: e.message, backtrace: e.backtrace } }
      rescue StandardError => e
        rlog.error "[Runner] exception in #{runner_class}##{function}: #{e.message}"
        result = { success: false, status: status, error: { class: e.class.name, message: e.message, backtrace: e.backtrace } }
        if runner_class.respond_to?(:handle_runner_exception)
          begin
            runner_class.handle_runner_exception(e,
                                                 **opts,
                                                 runner_class:  runner_class,
                                                 args:          args,
                                                 function:      function,
                                                 task_id:       task_id,
                                                 generate_task: generate_task,
                                                 check_subtask: check_subtask)
          rescue Legion::Exception::HandledTask => handled
            rlog.debug "[Runner] HandledTask raised while handling exception in #{runner_class}##{function}: #{handled.message}"
          rescue StandardError => handler_error
            rlog.error "[Runner] exception handler failed: #{handler_error.class}: #{handler_error.message}"
          end
        end
        raise unless catch_exceptions
      ensure
        original_error = $ERROR_INFO
        begin
          duration_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started_at) * 1000).round
          rlog.info "[Runner] complete: #{runner_class}##{function} status=#{status} duration_ms=#{duration_ms}"
          emit_outcome(task_context: task_context, status: status, restricted: restricted, result: result)
          if check_subtask && status == 'task.completed'
            Legion::Transport::Messages::CheckSubtask.new(**opts.except(:exchange),
                                                          runner_class:  task_context.fetch(:runner_class),
                                                          function:      function,
                                                          result:        result,
                                                          original_args: args,
                                                          task_id:       task_id,
                                                          master_id:     master_id).publish
          end
          runner_record_audit(task_context: task_context, status: status, result: result, duration_ms: duration_ms, rlog: rlog) if defined?(Legion::Audit)
        rescue StandardError => e
          rlog.error "[Runner] outcome reporting failed: #{e.class}: #{e.message}"
          raise unless original_error
        end
      end
      { success: status == 'task.completed', status: status, result: result, task_id: task_id }
    end

    def self.emit_outcome(task_context:, status:, restricted:, result:, **)
      event = task_context.slice(:task_id, :function, :tenant_id, :attempt_id).merge(runner_class: task_context[:runner_class].to_s, status: status)
      event[:gaia_private] = true if restricted || (result.is_a?(Hash) && Legion::TaskOutcomeObserver.private_outcome?(payload: result))
      # A skip or cancellation does not establish that the operation failed.
      # Keep both out of error alerts and learning from failed executions.
      name = %w[task.completed task.skipped task.cancelled].include?(status) ? status : 'task.failed'
      Legion::Events.emit(name, **event)
      return if task_context[:task_id].nil?

      # Only relationship children need their public result for a later turn.
      updates = { task_id: task_context[:task_id], status: status }
      updates[:results] = result if task_context[:relationship_id] && !event[:gaia_private] && status != 'task.exception' && result.is_a?(Hash)
      Legion::Runner::Status.update(**updates)
    end
    private_class_method :emit_outcome

    def self.derive_lex_tag(runner_class)
      name = runner_class.is_a?(String) ? runner_class : runner_class.to_s
      parts = name.split('::')
      ext_idx = parts.index('Extensions')
      return parts.last.downcase unless ext_idx && parts[ext_idx + 1]

      parts[ext_idx + 1].gsub(/([A-Z]++)([A-Z][a-z])/, '\1_\2')
                        .gsub(/([a-z\d])([A-Z])/, '\1_\2')
                        .downcase
    end

    def self.runner_logger(tag)
      @runner_loggers ||= {}
      @runner_loggers[tag] ||= Legion::Logging::Logger.new(lex: tag)
    end

    def self.runner_record_audit(task_context:, status:, result:, duration_ms:, rlog:)
      error_message = status == 'task.exception' ? result&.dig(:error, :message) : nil
      Legion::Audit.record(
        event_type:     'runner_execution',
        principal_id:   task_context[:principal_id] || task_context[:worker_id] || 'system',
        principal_type: task_context[:principal_type] || 'system',
        action:         'execute',
        resource:       "#{task_context[:runner_class]}/#{task_context[:function]}",
        source:         task_context[:source] || 'unknown',
        status:         status == 'task.completed' ? 'success' : 'failure',
        duration_ms:    duration_ms,
        detail:         { task_id: task_context[:task_id], error: error_message }
      )
    rescue StandardError => e
      rlog.debug("Audit in runner.run failed: #{e.message}")
    end

    private_class_method :runner_record_audit
  end
end
