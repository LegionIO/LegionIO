# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging/helper'
require 'legion/runner/outcome'
require 'legion/extensions/definitions'
require 'legion/task_outcome_observer'
require 'legion/audit'
require 'legion/runner/log'
require 'legion/runner/status'
require 'legion/context'
require 'legion/transport'
require 'legion/transport/messages/check_subtask'
require 'legion/transport/messages/task_update'

module Legion
  module Runner
    extend Legion::Logging::Helper

    LOCAL_BOUND_CONTEXT_FIELDS = %i[
      function_id tenant_id chain_id local_operation entry_binding parent_id master_id relationship_id
      principal_id principal_type originating_principal_id originating_principal_type principal_source principal_authenticated operation_owner
    ].freeze

    def self.run(runner_class:, function:, task_id: nil, args: nil, check_subtask: true, generate_task: true, parent_id: nil, master_id: nil, catch_exceptions: false, **opts) # rubocop:disable Layout/LineLength, Metrics/ParameterLists
      started_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      lex_tag = derive_lex_tag(runner_class)
      rlog = runner_logger(lex_tag)
      stopped = Legion::Runner::Status.stopped_status(task_id: task_id, token: opts[:execution_token], **opts.slice(:tenant_id, :attempt_id, :function_id))
      if stopped
        rlog.info "[Runner] skipped: #{runner_class}##{function} task_id=#{task_id} status=#{stopped}"
        return { success: false, status: stopped, result: nil, task_id: task_id }
      end
      status = 'task.exception'
      result = nil
      unhandled = nil
      admission_held = false
      task_context = opts.merge(task_id: task_id, parent_id: parent_id, master_id: master_id, function: function, runner_class: runner_class)
      restricted = [opts, args].any? { |input| input.is_a?(Hash) && Legion::TaskOutcomeObserver.private_outcome?(payload: input) }
      begin
        rlog.info "[Runner] start: #{runner_class}##{function} task_id=#{task_id}"
        runner_class = Kernel.const_get(runner_class) if runner_class.is_a? String
        task_context[:runner_class] = runner_class.to_s
        args = opts if args.nil?
        managed = prepare_managed_execution(runner_class: runner_class, function: function, task_id: task_id, args: args,
                                            task_context: task_context, options: opts)
        if managed[:held]
          admission_held = true
          return managed[:response]
        end

        task_id = ensure_task_id(task_id: task_id, generate_task: generate_task, runner_class: runner_class, function: function,
                                 parent_id: parent_id, master_id: master_id, options: opts)
        task_context[:task_id] = task_id
        args[:task_id] = task_id unless task_id.nil?
        args[:master_id] = master_id unless master_id.nil?
        args[:parent_id] = parent_id unless parent_id.nil?

        raise 'No Function defined' if function.nil?

        result = invoke_function(runner_class: runner_class, function: function, args: args, task_context: task_context)
        status = Legion::Runner::Outcome.status(result: result)
      rescue Legion::Exception::HandledTask => e
        handle_exception(e, level: :warn, operation: :handled_task, task_id: task_id)
        result = { success: false, status: status, error: { class: e.class.name, message: e.message, backtrace: e.backtrace } }
      rescue StandardError => e
        handle_exception(e, level: :error, operation: :run_task, task_id: task_id, handled: catch_exceptions)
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
            handle_exception(handled, level: :warn, operation: :handled_runner_error, task_id: task_id)
          rescue StandardError => handler_error
            handle_exception(handler_error, level: :error, operation: :handle_runner_exception, task_id: task_id)
          end
        end
        unless catch_exceptions
          unhandled = e
          raise
        end
      ensure
        unless admission_held
          # Only a subscription knows if it actually published a retry. Leave
          # its tracked task eligible for the next attempt in that case.
          begin
            delivery = block_given? ? yield(error: unhandled, task_id: task_id) : nil
            unless unhandled && delivery == :retried
              status, result = finish_task(task_context: task_context, status: status, result: result, restricted: restricted, runner_class: runner_class,
                                           started_at: started_at, check_subtask: check_subtask, args: args, rlog: rlog)
            end
          rescue StandardError => e
            raise unless unhandled

            handle_exception(e, level: :error, operation: :report_task_outcome, task_id: task_id)
          end
        end
      end
      { success: status == 'task.completed', status: status, result: result, task_id: task_id }
    end

    def self.managed_entry?(runner_class:, function:, options:)
      return true if (options[:entry_binding] || options['entry_binding']).is_a?(Hash)

      declared_entry_binding(runner_class: runner_class, function: function)&.[](:required) == true
    end
    private_class_method :managed_entry?

    def self.managed_entry_hold(task_id:, reason: :managed_admission_unavailable)
      { success: false, status: 'task.blocked', task_id: task_id,
        result: { success: false, reason: reason || :managed_admission_unavailable } }
    end
    private_class_method :managed_entry_hold

    def self.prepare_managed_execution(runner_class:, function:, args:, task_context:, **details)
      task_id, options = details.values_at(:task_id, :options)
      context_options = options.merge(task_context.slice(:parent_id, :master_id, :relationship_id))
      return { held: false } unless managed_execution?(runner_class: runner_class, function: function, task_id: task_id, args: args,
                                                       options: context_options)
      return { held: true, response: managed_entry_hold(task_id: task_id) } if task_id.nil?

      claim = claim_managed_execution(task_context: task_context, args: args)
      return { held: true, response: managed_entry_hold(task_id: task_id, reason: claim[:reason]) } unless claim[:may_execute] == true

      task_context[:attempt_id] = claim[:attempt_id]
      task_context[:execution_token] = claim[:execution_token]
      { held: false }
    end
    private_class_method :prepare_managed_execution

    def self.managed_execution?(runner_class:, function:, task_id:, args:, options:)
      return false if local_bound_source?(runner_class: runner_class, function: function, task_id: task_id, args: args, options: options)

      managed_entry?(runner_class: runner_class, function: function, options: options) || Legion::Runner::Status.managed_task?(task_id: task_id)
    end
    private_class_method :managed_execution?

    def self.local_bound_source?(runner_class:, function:, task_id:, args:, options:)
      return false unless options[:local_bound_task] == true

      context = Legion::Runner::Status.local_bound_source_context(task_id: task_id, args: args) ||
                Legion::Runner::Status.local_bound_child_context(task_id: task_id, args: args)
      return false unless context
      return false unless context[:runner_class] == runner_class.to_s && context[:function] == function.to_s

      LOCAL_BOUND_CONTEXT_FIELDS.all? do |field|
        !context.key?(field) || options[field] == context[field]
      end
    end
    private_class_method :local_bound_source?

    def self.ensure_task_id(task_id:, generate_task:, runner_class:, function:, **details)
      return task_id unless task_id.nil? && generate_task

      parent_id, master_id, options = details.values_at(:parent_id, :master_id, :options)
      Legion::Runner::Status.generate_task_id(function: function, runner_class: runner_class, parent_id: parent_id,
                                              master_id: master_id, task_id: task_id, **options.except(:status))&.dig(:task_id)
    end
    private_class_method :ensure_task_id

    def self.claim_managed_execution(task_context:, args:)
      binding = Legion::Runner::Status.verified_managed_execution_context(task_context: task_context, args: args)
      return { success: false, may_execute: false, reason: :execution_claim_unavailable } unless binding

      updater = tasker_updater
      return { success: false, may_execute: false, reason: :execution_claim_unavailable } unless updater

      task_context[:entry_binding] = binding
      claim = updater.claim_execution(task_id: task_context[:task_id], function_id: task_context[:function_id], args: args, context: task_context)
      unless valid_execution_claim?(claim: claim, task_id: task_context[:task_id])
        return { success: false, may_execute: false, reason: :execution_claim_unavailable }
      end

      claim
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: :claim_managed_execution, task_id: task_context[:task_id])
      { success: false, may_execute: false, reason: :execution_claim_unavailable }
    end
    private_class_method :claim_managed_execution

    def self.tasker_updater
      return unless Legion::Extensions.const_defined?(:Tasker, false)

      tasker = Legion::Extensions.const_get(:Tasker, false)
      return unless tasker.const_defined?(:Runners, false)

      runners = tasker.const_get(:Runners, false)
      return unless runners.const_defined?(:Updater, false)

      updater = runners.const_get(:Updater, false)
      updater if updater.singleton_class.method_defined?(:claim_execution)
    end
    private_class_method :tasker_updater

    def self.valid_execution_claim?(claim:, task_id:)
      claim.is_a?(Hash) && claim[:success] == true && claim[:claimed] == true && claim[:may_execute] == true &&
        claim[:task_id] == task_id && claim[:status] == 'task.running' &&
        [claim[:attempt_id], claim[:execution_token]].all? { |value| value.is_a?(String) && !value.empty? }
    end
    private_class_method :valid_execution_claim?

    def self.declared_entry_binding(runner_class:, function:, **)
      return unless function.is_a?(String) || function.is_a?(Symbol)

      target = runner_class
      if runner_class.is_a?(String)
        return unless runner_class.match?(/\A(?:::)?[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*\z/)

        target = Object
        runner_class.split('::').reject(&:empty?).each do |part|
          return nil unless target.is_a?(Module) && target.const_defined?(part, false) && !target.autoload?(part, false)

          target = target.const_get(part, false)
        end
      end
      return unless target.is_a?(Legion::Extensions::Definitions)

      declaration = target.definition_for(function.to_sym)&.[](:entry_binding)
      return if declaration.nil? || declaration == false
      raise ArgumentError, 'entry_binding declaration must be a Hash' unless declaration.is_a?(Hash)

      declaration
    end

    def self.invoke_function(runner_class:, function:, args:, task_context:, **)
      Legion::Context.with_task_context(task_context) do
        if runner_class.respond_to?(:with_log_context)
          runner_class.with_log_context(function) { runner_class.send(function, **args) }
        else
          runner_class.send(function, **args)
        end
      end
    end
    private_class_method :invoke_function

    def self.finish_task(task_context:, status:, result:, restricted:, **details)
      task_id = task_context[:task_id]
      duration_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - details.fetch(:started_at)) * 1000).round
      event = outcome_event(task_context: task_context, status: status, restricted: restricted, result: result,
                            runner_class: details.fetch(:runner_class))
      saved = save_outcome(task_context: task_context, event: event, result: result, runner_class: details.fetch(:runner_class)) if task_id
      if saved.is_a?(Hash) && saved[:changed] == false
        details.fetch(:rlog).info "[Runner] superseded: task_id=#{task_id} status=#{saved.fetch(:status)}"
        return [saved.fetch(:status), nil]
      end

      unless Legion::Transport::Task::Protocol::TERMINAL_STATUSES.include?(status)
        details.fetch(:rlog).info "[Runner] pending: task_id=#{task_id} status=#{status} duration_ms=#{duration_ms}"
        return [status, result]
      end

      error = status == 'task.exception' && result.is_a?(Hash) ? result[:error] : nil
      error_message = (error.is_a?(Hash) ? error[:message] : error)&.to_s&.dup
      report_outcome(saved: saved, event: event, task_context: task_context, duration_ms: duration_ms, result: result, error_message: error_message, **details)
      [status, result]
    end
    private_class_method :finish_task

    def self.outcome_event(task_context:, status:, restricted:, result:, runner_class:)
      event = task_context.slice(:task_id, :function, :tenant_id, :attempt_id).merge(runner_class: task_context[:runner_class].to_s, status: status)
      if restricted || (result.is_a?(Hash) && Legion::TaskOutcomeObserver.private_outcome?(payload: result))
        event[:gaia_private] = true
      elsif status != 'task.exception' && runner_class.is_a?(Legion::Extensions::Definitions)
        definition = runner_class.definition_for(task_context[:function].to_sym)
        code = Legion::Runner::Outcome.observation_code(result: result, definition: definition)
        event[:outcome_code] = code if code
      end
      event
    end
    private_class_method :outcome_event

    def self.save_outcome(task_context:, event:, result:, runner_class:, **)
      updates = event.slice(:task_id, :status, :tenant_id)
      if task_context[:entry_binding].is_a?(Hash) && task_context[:execution_token] && task_context[:function_id]
        updates[:function_id] = task_context[:function_id]
      end
      updates[:token] = task_context[:execution_token] if task_context[:execution_token]
      if Legion::Transport::Task::Protocol::TERMINAL_STATUSES.include?(event[:status])
        updates[:runner_outcome] = event.slice(:runner_class, :attempt_id, :outcome_code)
        updates[:runner_outcome].merge!(function: event[:function].to_s, gaia_private: event[:gaia_private] == true)
      elsif event[:attempt_id]
        updates[:attempt_id] = event[:attempt_id]
      end

      # Only an opted-in function's own verdict can require a queued task.
      # Incoming task metadata and business arguments cannot select this guard.
      if event[:status] == 'task.skipped' && result.is_a?(Hash) && result[:skip_if_queued] == true &&
         runner_class.is_a?(Legion::Extensions::Definitions) && runner_class.definition_for(event[:function].to_sym)&.[](:conditional_skip) == :queued
        updates[:skip_if_queued] = true
      end

      stored = task_result(runner_class: runner_class, event: event, result: result, child: task_context[:relationship_id])
      updates[:results] = stored if stored
      saved = Legion::Runner::Status.update(**updates)
      receipt = Legion::Runner::Status.persisted_outcome_receipt(task: saved, status: event[:status])
      event.merge!(receipt) if receipt
      saved
    end
    private_class_method :save_outcome

    # A later relationship check can verify a completed parent's disposition
    # without persisting the payload. Only the executing method declares fields.
    def self.task_result(runner_class:, event:, result:, child:, **)
      return if event[:gaia_private] || event[:status] == 'task.exception' || !result.is_a?(Hash)

      fields = persisted_outputs(runner_class: runner_class, function: event[:function])
      return child ? result : nil if fields.empty?
      return unless event[:status] == 'task.completed'

      result.slice(*fields)
    end
    private_class_method :task_result

    def self.persisted_outputs(runner_class:, function:, **)
      return [] unless runner_class.is_a?(Legion::Extensions::Definitions)

      outputs = runner_class.definition_for(function.to_sym)&.dig(:outputs)
      return [] unless outputs.is_a?(Hash)

      outputs.select { |_, field| field.is_a?(Hash) && field[:persist] == true }.keys
    end
    private_class_method :persisted_outputs

    def self.report_outcome(saved:, event:, task_context:, duration_ms:, **details)
      rlog, check_subtask, args, result, error_message = details.values_at(:rlog, :check_subtask, :args, :result, :error_message)
      # Tasker emits the event on the database owner after applying TaskUpdate.
      # A broker confirmation only means the status message was accepted.
      forwarded = saved.is_a?(Hash) && saved[:accepted] == true
      report = lambda do
        status = event.fetch(:status)
        if forwarded
          rlog.info "[Runner] forwarded: task_id=#{event[:task_id]} status=#{status} duration_ms=#{duration_ms}"
        else
          rlog.info "[Runner] complete: #{event[:runner_class]}##{event[:function]} status=#{status} duration_ms=#{duration_ms}"
          name = %w[task.completed task.skipped task.cancelled].include?(status) ? status : 'task.failed'
          Legion::Events.emit(name, **event)
        end
        runner_record_audit(task_context: task_context, status: status, error_message: error_message, duration_ms: duration_ms, forwarded: forwarded)
        if check_subtask && status == 'task.completed'
          confirmed = forwarded || active_relationship?(saved: saved, chain_id: task_context[:chain_id])
          publish_check(task_context: task_context, result: result, args: args, confirmed: confirmed, restricted: event[:gaia_private])
        end
      end

      if saved.is_a?(Sequel::Model) && saved.class.db.in_transaction?
        # Callers may reuse their input and the returned object before commit.
        # Capture the outgoing JSON before returning either to them.
        event = event.transform_values(&:dup)
        if check_subtask && event[:status] == 'task.completed'
          args, result, task_context = Legion::JSON.load(Legion::JSON.dump([args, result, task_context]))
        else
          task_context = task_context.transform_values { |value| value.is_a?(String) ? value.dup : value }
        end
        expected = saved.values.slice(:id, :function_id, :status, :cancelled_at, :execution_token, :attempt_id, :tenant_id).transform_values(&:dup)
        expected[:results] = saved.values[:results].dup if saved.values[:results]
        saved.class.db.after_commit(savepoint: true) { report.call if saved.class.where(expected).any? }
      else
        report.call
      end
    end
    private_class_method :report_outcome

    # Standalone jobs can run without Tasker. Only tracked jobs with a
    # matching relationship require a confirmed handoff to the next stage.
    def self.active_relationship?(saved:, chain_id:, **)
      return false unless saved.is_a?(Sequel::Model) && saved[:function_id]

      scope = [{ allow_new_chains: true }]
      scope << { chain_id: chain_id } if chain_id
      !Legion::Data::Model::Relationship.where(trigger_id: saved[:function_id], active: true).where(Sequel.|(*scope)).empty?
    end
    private_class_method :active_relationship?

    def self.publish_check(task_context:, confirmed:, restricted:, **work)
      # A function may take a business status such as "failed". Tasker reads
      # top-level status as the parent state. Keep business input in original_args.
      fields = task_context.except(:status, :exchange, :parent_id, :token, :publisher_confirm, :mandatory, :spool, :return_result, :publish_confirm_timeout_ms)
      fields[:function] = fields[:function].to_s if fields[:function].is_a?(Symbol)
      fields[:required_parent_status] = 'task.completed' if task_context[:task_id]
      fields[:gaia_private] = true if restricted && task_context[:task_id]
      message = Legion::Transport::Messages::CheckSubtask.new(**fields, result: work.fetch(:result), original_args: work.fetch(:args))
      return message.publish unless confirmed

      Legion::Runner::Status.publish_task_message(message: message, task_id: task_context[:task_id], confirmed: true)
    end
    private_class_method :publish_check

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

    def self.runner_record_audit(task_context:, status:, error_message:, duration_ms:, **details)
      disposition = status == 'task.completed' ? 'success' : 'failure'
      disposition = 'forwarded' if details[:forwarded]
      Legion::Audit.record(
        event_type:     'runner_execution',
        principal_id:   task_context[:principal_id] || task_context[:worker_id] || 'system',
        principal_type: task_context[:principal_type] || 'system',
        action:         'execute',
        resource:       "#{task_context[:runner_class]}/#{task_context[:function]}",
        source:         task_context[:source] || 'unknown',
        status:         disposition,
        duration_ms:    duration_ms,
        detail:         { task_id: task_context[:task_id], error: error_message }
      )
    rescue NameError, ArgumentError, TypeError
      raise
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: :record_runner_audit, task_id: task_context[:task_id])
    end

    private_class_method :runner_record_audit
  end
end
