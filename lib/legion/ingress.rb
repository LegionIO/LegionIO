# frozen_string_literal: true

require_relative 'digital_worker/registry'

module Legion
  module Ingress
    MAX_PAYLOAD_SIZE = 524_288 # 512KB serialized
    RUNNER_CLASS_PATTERN = /\A[A-Z][A-Za-z0-9:]+\z/
    FUNCTION_PATTERN = /\A[a-z_][a-z0-9_]*[!?]?\z/

    class PayloadTooLarge < StandardError; end
    class InvalidRunnerClass < StandardError; end
    class InvalidFunction < StandardError; end

    class << self
      # Normalize a payload from any source into a runner-compatible message hash.
      # This is the universal entry point — AMQP subscriptions, HTTP webhooks, CLI
      # commands, and API endpoints all feed through here.
      #
      # @param payload [Hash, String] raw payload (JSON string or hash)
      # @param runner_class [String, Class, nil] target runner class
      # @param function [String, Symbol, nil] target function name
      # @param source [String] origin identifier (amqp, http, cli, etc.)
      # @param opts [Hash] additional context merged into the message
      # @return [Hash] normalized message ready for Runner.run
      def normalize(payload:, runner_class: nil, function: nil, source: 'unknown', **opts)
        message = parse_payload(payload)

        if message.is_a?(Hash)
          serialized_size = Legion::JSON.dump(message).bytesize
          raise PayloadTooLarge, "payload exceeds #{MAX_PAYLOAD_SIZE} bytes" if serialized_size > MAX_PAYLOAD_SIZE
        end

        message[:runner_class] = runner_class || message[:runner_class]
        message[:function] = function || message[:function]
        message[:source] = source
        message[:timestamp] ||= Time.now.to_i
        message[:datetime] ||= Time.at(message[:timestamp]).to_datetime.to_s
        message.merge(opts)
      end

      # Normalize and execute via Legion::Runner.run.
      # Returns the runner result hash.
      def run(payload:, runner_class: nil, function: nil, source: 'unknown', principal: nil, **opts, &) # rubocop:disable Metrics/ParameterLists,Metrics/MethodLength
        Legion::Logging.info "[Ingress] run: source=#{source} runner_class=#{runner_class} function=#{function}"
        check_subtask = opts.fetch(:check_subtask, true)
        generate_task = opts.fetch(:generate_task, true)
        message = normalize(payload: payload, runner_class: runner_class,
                            function: function, source: source,
                            **opts.except(:check_subtask, :generate_task, :principal))

        Legion::Logging.debug "[Ingress] payload keys: #{message.keys}"

        rc = message.delete(:runner_class)
        fn = message.delete(:function)

        if rc.nil?
          Legion::Logging.warn '[Ingress] runner_class is missing'
          raise 'runner_class is required'
        end
        raise 'function is required' if fn.nil?

        rc_str = rc.to_s
        raise InvalidRunnerClass, "invalid runner_class format: #{rc_str}" unless rc_str.match?(RUNNER_CLASS_PATTERN)

        fn_str = fn.to_s
        raise InvalidFunction, "invalid function format: #{fn_str}" unless fn_str.match?(FUNCTION_PATTERN)

        if %w[api acp].include?(source.to_s) && local_only?(runner_class: rc, function: fn)
          return { success: false, status: 'task.blocked', error: { code: 'local_only', message: 'This operation is local only' } }
        end

        unless extension_dispatch_allowed?(rc)
          return {
            success: false,
            status:  'task.blocked',
            error:   { code: 'extension_quiescing', message: "extension for #{rc} is not accepting new work" }
          }
        end

        # RAI invariant #2: registration precedes permission
        if defined?(Legion::DigitalWorker::Registry) && message[:worker_id]
          Legion::DigitalWorker::Registry.validate_execution!(
            worker_id:        message[:worker_id],
            required_consent: message[:required_consent]
          )
        end

        if defined?(Legion::Rbac.authorize_execution!)
          principal ||= Legion::Rbac::Principal.local_admin
          Legion::Rbac.authorize_execution!(principal: principal, runner_class: rc.to_s, function: fn.to_s)
        end

        if (reason = bound_entry_unavailable_reason(runner_class: rc, function: fn, message: message))
          return { success: false, status: 'task.blocked',
                   error: { code: reason.to_s, message: 'Native managed submission is unavailable' } }
        end

        Legion::Events.emit('ingress.received', runner_class: rc.to_s, function: fn, source: source)

        resolved_rc = begin
          resolve_runner_class(rc)
        rescue InvalidRunnerClass
          rc
        end

        local_dispatch = local_runner?(rc, function: fn)
        if local_dispatch
          Legion::Logging.debug "[Ingress] local execution without task creation: #{rc}.#{fn}"
          check_subtask = false
          generate_task = false
        end

        runner_block = lambda {
          ctx = message.merge(runner_class: rc.to_s, function: fn.to_s)
          Legion::Context.with_task_context(ctx) do
            if local_dispatch
              # Local execution delivers the full message as kwargs (main's
              # contract). The payload's task_id/args keys must not be consumed
              # by Runner.run's control params, and local execution never
              # creates or updates task records.
              Legion::Runner.run(
                runner_class:  resolved_rc,
                function:      fn,
                args:          message,
                check_subtask: false,
                generate_task: false, &
              )
            else
              Legion::Runner.run(
                **message,
                runner_class:  resolved_rc,
                function:      fn,
                check_subtask: check_subtask,
                generate_task: generate_task, &
              )
            end
          end
        }

        if defined?(Legion::Telemetry::OpenInference)
          Legion::Telemetry::OpenInference.tool_span(name: "#{rc}.#{fn}", parameters: message) { |_span| runner_block.call }
        else
          runner_block.call
        end
      rescue PayloadTooLarge => e
        Legion::Logging.error "[Ingress] payload_too_large: #{e.message}"
        { success: false, status: 'task.blocked', error: { code: 'payload_too_large', message: e.message } }
      rescue InvalidRunnerClass => e
        Legion::Logging.error "[Ingress] invalid_runner_class: #{e.message}"
        { success: false, status: 'task.blocked', error: { code: 'invalid_runner_class', message: e.message } }
      rescue InvalidFunction => e
        Legion::Logging.error "[Ingress] invalid_function: #{e.message}"
        { success: false, status: 'task.blocked', error: { code: 'invalid_function', message: e.message } }
      rescue Legion::DigitalWorker::Registry::WorkerNotFound => e
        Legion::Logging.error "[Ingress] worker_not_found: #{e.message}"
        { success: false, status: 'task.blocked', error: { code: 'worker_not_found', message: e.message } }
      rescue Legion::DigitalWorker::Registry::WorkerNotActive => e
        Legion::Logging.error "[Ingress] worker_not_active: #{e.message}"
        { success: false, status: 'task.blocked', error: { code: 'worker_not_active', message: e.message } }
      rescue Legion::DigitalWorker::Registry::InsufficientConsent => e
        Legion::Logging.error "[Ingress] insufficient_consent: #{e.message}"
        { success: false, status: 'task.blocked', error: { code: 'insufficient_consent', message: e.message } }
      end

      def local_runner?(runner_class, function: nil, **)
        # Standalone Ingress loads before the host installs extension discovery.
        return false unless defined?(Legion::Extensions.local_tasks)

        entries = Legion::Extensions.local_tasks
        return false unless entries && runner_class

        entries.any? do |entry|
          target = entry[:runner_module]
          next false unless target && (target == runner_class || target.name == runner_class)

          # An alias may handle just one function on a shared runner.
          selector = entry[:runner_function]
          function.nil? || selector.nil? || function.to_s == selector.to_s
        end
      end

      def reset_runner_cache!
        @registered_runner_modules = nil
      end

      private

      def bound_entry_unavailable_reason(runner_class:, function:, message:)
        declaration = Legion::Runner.declared_entry_binding(runner_class: runner_class, function: function)
        return unless declaration.is_a?(Hash) && declaration[:required] == true
        return :binding_declaration_invalid if declaration[:scope_kind].to_s.empty?

        if declaration[:scope_kind].to_s == 'project'
          metadata = Legion::Context.current_session&.metadata
          project = metadata[:project] if metadata.is_a?(Hash)
          return :project_scope_unavailable unless project.is_a?(String) && !project.strip.empty?
        end
        return selector_entry_unavailable_reason(declaration: declaration, message: message) if declaration[:selector] || declaration[:chains]

        name = declaration[:chain_name]
        return :chain_unavailable unless name.is_a?(String) && !name.empty?
        return :managed_admission_unavailable unless Legion::Settings[:data][:connected] && defined?(Legion::Data::Model::Chain)
        return :tenant_unavailable if Legion::TenantContext.current.nil?

        return :root_function_unavailable unless registered_bound_function?(runner_class: runner_class, function: function)

        chains = Legion::Data::Model::Chain.where(name: name).all
        return :chain_unavailable if chains.empty?
        return :chain_ambiguous unless chains.one?
        return :chain_inactive unless chains.first[:active] == true
        return :chain_override if message[:chain_id] && message[:chain_id] != chains.first[:id]
        return :chain_override if message[:chain_name] && message[:chain_name] != name

        :managed_admission_unavailable
      end

      def registered_bound_function?(runner_class:, function:)
        runners = Legion::Data::Model::Runner.where(namespace: runner_class.to_s).all
        return false unless runners.one? && runners.first[:active] == true

        functions = Legion::Data::Model::Function.where(runner_id: runners.first[:id], name: function.to_s).all
        extensions = Legion::Data::Model::Extension.where(id: runners.first[:extension_id]).all
        functions.one? && functions.first[:active] == true && extensions.one? && extensions.first[:active] == true
      end

      def selector_entry_unavailable_reason(declaration:, message:)
        selector = declaration[:selector]
        chains = declaration[:chains]
        return :binding_declaration_invalid unless (selector.is_a?(Symbol) || selector.is_a?(String)) &&
                                                   !selector.to_s.empty? && chains.is_a?(Hash) && !chains.empty?

        key = selector.to_sym
        return :selector_override if message.key?(key) || (message[:args].is_a?(Hash) && message[:args].key?(key))

        :managed_admission_unavailable
      end

      # Generic task endpoints do not pass through the typed route registry.
      # Respect native module and function opt-outs before any task or span
      # can capture arguments. Never load a new constant to inspect policy.
      def local_only?(runner_class:, function:, **)
        target = Object
        policy = nil
        runner_class.to_s.split('::').each do |part|
          break unless target.is_a?(Module)

          constant = target.constants(false).find { |declared| declared.to_s == part }
          break if !constant || target.autoload?(constant, false)

          target = target.const_get(constant, false)
          policy = target if target.respond_to?(:remote_invocable?)
        end
        return true if policy && policy.remote_invocable? == false

        target.respond_to?(:definition_for) && target.definition_for(function.to_sym)&.dig(:remote_invocable) == false
      end

      def extension_dispatch_allowed?(runner_class)
        return true unless defined?(Legion::Extensions) && Legion::Extensions.respond_to?(:dispatch_allowed_for_runner?)

        Legion::Extensions.dispatch_allowed_for_runner?(runner_class)
      end

      def resolve_runner_class(runner_class)
        return runner_class unless runner_class.is_a?(String)

        raise InvalidRunnerClass, "invalid runner_class format: #{runner_class}" unless runner_class.match?(RUNNER_CLASS_PATTERN)

        resolved = registered_runner_modules[runner_class]
        raise InvalidRunnerClass, "unregistered runner_class: #{runner_class}" unless resolved

        resolved
      end

      def registered_runner_modules
        return @registered_runner_modules if defined?(@registered_runner_modules) && @registered_runner_modules

        modules = {}
        if defined?(Legion::Extensions) && Legion::Extensions.respond_to?(:loaded_extension_modules)
          Legion::Extensions.loaded_extension_modules.each do |mod|
            modules[mod.to_s] = mod
          end
        end
        if defined?(Legion::Extensions) && Legion::Extensions.local_tasks.is_a?(Array)
          Legion::Extensions.local_tasks.each do |t|
            mod = t[:runner_module]
            modules[mod.to_s] = mod if mod
          end
        end
        @registered_runner_modules = modules
      end

      def parse_payload(payload)
        case payload
        when Hash
          payload.transform_keys(&:to_sym)
        when String
          Legion::JSON.load(payload).transform_keys(&:to_sym)
        when NilClass
          {}
        else
          { value: payload }
        end
      end
    end
  end
end
