# frozen_string_literal: true

require 'digest/sha2'
require_relative 'digital_worker/registry'
require 'legion/identity/process'
require 'legion/json'
require 'legion/tenant_context'

module Legion
  module Ingress
    MAX_PAYLOAD_SIZE = 524_288 # 512KB serialized
    RUNNER_CLASS_PATTERN = /\A[A-Z][A-Za-z0-9:]+\z/
    FUNCTION_PATTERN = /\A[a-z_][a-z0-9_]*[!?]?\z/
    ADMISSION_ORIGIN_FIELDS = %i[invocation_ref invocation_digest].freeze
    ADMISSION_RESOLUTION_FIELDS = %i[
      success invocation_ref invocation_digest root_function_id chain_id graph_revision scope_ref tenant_id idempotency_key
    ].freeze
    ADMISSION_OPTIONAL_FIELDS = %i[request_revision request_digest].freeze
    ADMISSION_PREPARATION_FIELDS = %i[
      success invocation_ref invocation_digest root_function_id scope_ref tenant_id idempotency_key
    ].freeze
    VERIFIED_REQUEST_CONTEXT_FIELDS = %i[
      principal_id principal_type originating_principal_id originating_principal_type tenant_id principal_source principal_authenticated
    ].freeze
    LOCAL_OWNER_FIELDS = %i[
      principal_id principal_type originating_principal_id originating_principal_type principal_source principal_authenticated operation_owner
    ].freeze
    LOCAL_OWNER_RESOLVER_FIELDS = %i[task_id function_id source local_operation].concat(LOCAL_OWNER_FIELDS).freeze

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
      def run(payload:, runner_class: nil, function: nil, source: 'unknown', principal: nil, verified_request_context: nil,
              local_operation: false, **opts, &) # rubocop:disable Metrics/ParameterLists
        Legion::Logging.info "[Ingress] run: source=#{source} runner_class=#{runner_class} function=#{function}"
        check_subtask = opts.fetch(:check_subtask, true)
        generate_task = opts.fetch(:generate_task, true)
        message = normalize(payload: payload, runner_class: runner_class,
                            function: function, source: source,
                            **opts.except(:check_subtask, :generate_task, :principal))

        Legion::Logging.debug "[Ingress] payload keys: #{message.keys}"

        rc, fn = ingress_target!(message: message)
        target = { runner_class: rc, function: fn }
        request = { source: source, principal: principal, verified_request_context: verified_request_context, local_operation: local_operation }
        hold = execution_hold(target: target, message: message, request: request)
        return hold if hold

        Legion::Events.emit('ingress.received', runner_class: rc.to_s, function: fn, source: source)
        plan = execution_plan(target: target, request: request, controls: { check_subtask: check_subtask, generate_task: generate_task })
        return plan.fetch(:hold) if plan[:hold]

        invoke_with_telemetry(runner_class: rc, function: fn, message: message, source: source, plan: plan, &)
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

      # Validate a selected owner's persisted root custody before the owner makes
      # its one native Tasker submission. This boundary neither runs nor publishes
      # the destination; Tasker owns retained root creation and first delivery.
      def with_admission(function_id:, args:, source:, origin:, **)
        return admission_hold(reason: :managed_admission_unavailable) unless block_given?
        return admission_hold(reason: :managed_admission_unavailable) unless source.to_s == 'owner'
        return admission_hold(reason: :managed_admission_unavailable) unless function_id.is_a?(Integer) && function_id.positive? && args.is_a?(Hash)

        target = admission_target(function_id: function_id)
        return admission_hold(reason: target[:reason]) unless target[:success]

        declaration = target.fetch(:declaration)
        resolver = declaration[:origin_resolver]
        return admission_hold(reason: :managed_admission_unavailable) unless resolver.is_a?(Module) && resolver.respond_to?(:resolve_origin)

        local_owner_context = local_owner_admission_context(function_id: function_id) if declaration[:required] == false
        return admission_hold(reason: :local_owner_unavailable) if declaration[:required] == false && !local_owner_context

        resolver_input = { function_id: function_id, args: args, origin: origin }
        resolver_input[:task_context] = local_owner_context if local_owner_context
        resolved = resolver.resolve_origin(**resolver_input)
        return admission_hold(reason: resolved[:reason]) if resolved.is_a?(Hash) && resolved[:success] == false
        return admission_hold(reason: :managed_admission_unavailable) unless valid_admission_resolution?(resolved: resolved, origin: origin,
                                                                                                         function_id: function_id, declaration: declaration)

        tenant_id = resolved[:tenant_id]
        return admission_hold(reason: :tenant_unavailable) unless tenant_id == Legion::TenantContext.current
        return admission_hold(reason: :root_function_unavailable) unless admission_target_tenant_matches?(target: target, tenant_id: tenant_id)

        chain_name = admission_chain_name(declaration: declaration, resolved: resolved, args: args)
        return admission_hold(reason: :managed_admission_unavailable) unless chain_name

        chain = admission_chain(name: chain_name, chain_id: resolved[:chain_id])
        return admission_hold(reason: :chain_unavailable) unless chain

        manager = tasker_manager
        return admission_hold(reason: :managed_admission_unavailable) unless manager

        graph = manager.graph_revision(chain_id: chain[:id], tenant_id: tenant_id)
        return admission_hold(reason: :graph_revision_unavailable) unless valid_graph_revision?(graph: graph, expected: resolved[:graph_revision])

        yield(admission_context(target: target, declaration: declaration, chain: chain, resolved: resolved, source: source,
                                local_owner_context: local_owner_context))
      end

      # A selected owner uses this native boundary for a remotely invocable
      # root. Tasker owns idempotency, persistence, and publication.
      def submit_admitted_root(function_id:, args:, source:, origin:, **)
        with_admission(function_id: function_id, args: args, source: source, origin: origin) do |context|
          manager = tasker_manager
          manager.submit(function_id: function_id, args: args, context: context, idempotency_key: context.fetch(:idempotency_key))
        end
      end

      # Read the active graph commitment for an owner-originated LOCAL root
      # before that owner freezes its immutable association. The current
      # tracked runner supplies the source function and owner context; callers
      # cannot select a chain, tenant, binding, or identity through this API.
      def prepare_admitted_local_root(args:, source:, origin:, **)
        return admission_hold(reason: :managed_admission_unavailable) unless source.to_s == 'owner' && args.is_a?(Hash)

        function_id = Legion::Context.current_task_context&.[](:function_id)
        local_owner_context = local_owner_admission_context(function_id: function_id)
        return admission_hold(reason: :local_owner_unavailable) unless local_owner_context

        target = admission_target(function_id: function_id)
        return admission_hold(reason: target[:reason]) unless target[:success]

        declaration = target.fetch(:declaration)
        resolver = declaration[:origin_resolver]
        return admission_hold(reason: :managed_admission_unavailable) unless valid_optional_admission_declaration?(declaration: declaration) &&
                                                                             resolver.respond_to?(:prepare_origin)

        prepared = resolver.prepare_origin(function_id: function_id, args: args, origin: origin, task_context: local_owner_context)
        return admission_hold(reason: prepared[:reason]) if prepared.is_a?(Hash) && prepared[:success] == false
        return admission_hold(reason: :managed_admission_unavailable) unless valid_admission_preparation?(prepared: prepared, origin: origin,
                                                                                                          function_id: function_id, declaration: declaration)
        return admission_hold(reason: :tenant_unavailable) unless prepared[:tenant_id].nil?
        return admission_hold(reason: :root_function_unavailable) unless admission_target_tenant_matches?(target: target, tenant_id: nil)

        chain_name = admission_chain_name(declaration: declaration, resolved: prepared, args: args)
        return admission_hold(reason: :managed_admission_unavailable) unless chain_name

        chain = admission_chain(name: chain_name, chain_id: nil)
        return admission_hold(reason: :chain_unavailable) unless chain

        manager = tasker_manager
        return admission_hold(reason: :managed_admission_unavailable) unless manager

        graph = manager.graph_revision(chain_id: chain[:id], tenant_id: nil)
        return admission_hold(reason: :graph_revision_unavailable) unless valid_graph_revision_result?(graph: graph)

        resolved = prepared.merge(chain_id: chain[:id], graph_revision: graph.fetch(:graph_revision))
        context = admission_context(target: target, declaration: declaration, chain: chain, resolved: resolved, source: source,
                                    local_owner_context: local_owner_context)
        { success: true, root_function_id: function_id, tenant_id: nil, idempotency_key: context.fetch(:idempotency_key),
          entry_binding: context.fetch(:entry_binding) }
      end

      # A fixed owner may request a local bound root only after it has persisted
      # the original association that its declared resolver reopens. Tasker owns
      # the idempotent graph-CAS write and local scheduling; no API caller can
      # select this path or supply any bound metadata.
      def submit_admitted_local_root(function_id:, args:, source:, origin:, **)
        with_admission(function_id: function_id, args: args, source: source, origin: origin) do |context|
          manager = tasker_manager
          next admission_hold(reason: :managed_admission_unavailable) unless manager.respond_to?(:submit_local_root)

          manager.submit_local_root(
            function_id:     function_id,
            args:            args,
            context:         context.merge(local_operation: true),
            idempotency_key: context.fetch(:idempotency_key)
          )
        end
      end

      # A declaration may leave LOCAL API execution unbound while making the
      # owner-only admission boundary available after a durable owner origin is
      # present. The declaration itself is never request metadata.
      def local_operation_entry_binding_allowed?(runner_class:, function:, **)
        declaration = Legion::Runner.declared_entry_binding(runner_class: runner_class, function: function)
        declaration.nil? || valid_optional_admission_declaration?(declaration: declaration)
      end

      # A local bound root or Tasker-created local child is already persisted
      # by its native owner. Reopen it rather than accepting caller routing
      # metadata, then execute through Runner with CheckSubtask enabled.
      def run_admitted_local_root(task_id:, args:, **)
        context = Legion::Runner::Status.local_bound_source_context(task_id: task_id, args: args) ||
                  Legion::Runner::Status.local_bound_child_context(task_id: task_id, args: args)
        return admission_hold(reason: :local_root_unavailable) unless context
        return admission_hold(reason: :local_root_unavailable) unless extension_dispatch_allowed?(context.fetch(:runner_class))

        Legion::Runner.run(
          runner_class:     context.fetch(:runner_class),
          function:         context.fetch(:function),
          task_id:          context.fetch(:task_id),
          args:             args,
          check_subtask:    true,
          generate_task:    false,
          local_bound_task: true,
          source:           'owner',
          **context.except(:task_id, :runner_class, :function)
        )
      end

      private

      def ingress_target!(message:)
        runner_class = message.delete(:runner_class)
        function = message.delete(:function)
        if runner_class.nil?
          Legion::Logging.warn '[Ingress] runner_class is missing'
          raise 'runner_class is required'
        end
        raise 'function is required' if function.nil?
        raise InvalidRunnerClass, "invalid runner_class format: #{runner_class}" unless runner_class.to_s.match?(RUNNER_CLASS_PATTERN)
        raise InvalidFunction, "invalid function format: #{function}" unless function.to_s.match?(FUNCTION_PATTERN)

        [runner_class, function]
      end

      def execution_hold(target:, message:, request:)
        runner_class, function = target.values_at(:runner_class, :function)
        source, principal, local_operation = request.values_at(:source, :principal, :local_operation)
        if %w[api acp].include?(source.to_s) && local_only?(runner_class: runner_class, function: function) && local_operation != true
          return { success: false, status: 'task.blocked', error: { code: 'local_only', message: 'This operation is local only' } }
        end
        return local_operation_hold(reason: :local_operation_unavailable) if local_operation == true && source.to_s != 'api'
        return extension_quiescing_hold(runner_class: runner_class) unless extension_dispatch_allowed?(runner_class)

        validate_digital_worker!(message: message)
        authorize_execution!(principal: principal, runner_class: runner_class, function: function)
        bound_execution_hold(runner_class: runner_class, function: function, message: message)
      end

      def extension_quiescing_hold(runner_class:)
        { success: false, status: 'task.blocked',
          error: { code: 'extension_quiescing', message: "extension for #{runner_class} is not accepting new work" } }
      end

      def validate_digital_worker!(message:)
        return unless defined?(Legion::DigitalWorker::Registry) && message[:worker_id]

        Legion::DigitalWorker::Registry.validate_execution!(worker_id: message[:worker_id], required_consent: message[:required_consent])
      end

      def authorize_execution!(principal:, runner_class:, function:)
        return unless defined?(Legion::Rbac.authorize_execution!)

        Legion::Rbac.authorize_execution!(principal: principal || Legion::Rbac::Principal.local_admin,
                                          runner_class: runner_class.to_s, function: function.to_s)
      end

      def bound_execution_hold(runner_class:, function:, message:)
        reason = bound_entry_unavailable_reason(runner_class: runner_class, function: function, message: message)
        return unless reason

        { success: false, status: 'task.blocked',
          error: { code: reason.to_s, message: 'Native managed submission is unavailable' } }
      end

      def execution_plan(target:, request:, controls:)
        runner_class, function = target.values_at(:runner_class, :function)
        source, verified_request_context, local_operation = request.values_at(:source, :verified_request_context, :local_operation)
        if local_operation == true
          return local_operation_plan(runner_class: runner_class, function: function, source: source,
                                      verified_request_context: verified_request_context)
        end

        local_dispatch = local_runner?(runner_class, function: function)
        { local_dispatch: local_dispatch, runner_class: resolved_runner_class(runner_class),
          check_subtask: local_dispatch ? false : controls.fetch(:check_subtask),
          generate_task: local_dispatch ? false : controls.fetch(:generate_task),
          local_context: local_dispatch ? verified_request_context_for(source: source, context: verified_request_context) : {} }
      end

      def local_operation_plan(runner_class:, function:, source:, verified_request_context:)
        target = registered_local_operation_target(runner_class: runner_class, function: function)
        return { hold: local_operation_hold(reason: :local_operation_unavailable) } unless target

        context = verified_request_context_for(source: source, context: verified_request_context).except(:tenant_id)
        context = process_operation_context(source: source) if context.empty?
        return { hold: local_operation_hold(reason: :operation_owner_unavailable) } unless context

        { local_dispatch: true, runner_class: target.fetch(:runner_module), check_subtask: false, generate_task: true,
          local_context: context.merge(function_id: target.fetch(:function)[:id]), local_operation: true }
      end

      def resolved_runner_class(runner_class)
        resolve_runner_class(runner_class)
      rescue InvalidRunnerClass
        runner_class
      end

      def invoke_with_telemetry(runner_class:, function:, message:, source:, plan:, &)
        runner = -> { invoke_runner(runner_class: runner_class, function: function, message: message, source: source, plan: plan, &) }
        return runner.call unless defined?(Legion::Telemetry::OpenInference)

        Legion::Telemetry::OpenInference.tool_span(name: "#{runner_class}.#{function}", parameters: message) { |_span| runner.call }
      end

      def invoke_runner(runner_class:, function:, message:, source:, plan:, &)
        Legion::Context.with_task_context(message.merge(runner_class: runner_class.to_s, function: function.to_s)) do
          unless plan[:local_dispatch]
            return Legion::Runner.run(**message, runner_class: plan.fetch(:runner_class), function: function,
                                                 check_subtask: plan.fetch(:check_subtask), generate_task: plan.fetch(:generate_task), &)
          end

          Legion::Logging.debug "[Ingress] local execution tracked=#{plan[:local_operation] == true}: #{runner_class}.#{function}"
          context = plan.fetch(:local_context)
          context = context.merge(source: source.to_s, function_args: message, local_operation: true) if plan[:local_operation] == true
          Legion::Runner.run(runner_class: plan.fetch(:runner_class), function: function, args: message,
                             check_subtask: false, generate_task: plan.fetch(:generate_task), **context, &)
        end
      end

      def local_operation_hold(reason:)
        { success: false, status: 'task.blocked', error: { code: reason.to_s, message: 'Tracked local operation is unavailable' } }
      end

      def process_operation_context(source:)
        return unless source.to_s == 'api'

        process = Legion::Identity::Process
        return unless process.resolved? && process.persistent? && process.kind == :human
        return unless process.db_principal_id.is_a?(Integer) && process.db_principal_id.positive?
        return if %w[anonymous default fallback local system unknown].include?(process.source.to_s.downcase)

        owner = Digest::SHA256.hexdigest(Legion::JSON.dump(['legion-local-operation-v1', process.db_principal_id]))
        {
          principal_id:     "process:#{owner}",
          principal_type:   process.kind,
          principal_source: :process,
          operation_owner:  :process,
          source:           source.to_s
        }
      end

      def registered_local_operation_target(runner_class:, function:)
        return unless Legion::Settings[:data][:connected]

        runners = Legion::Data::Model::Runner.where(namespace: runner_class.to_s, active: true).all
        return unless runners.one?

        runner = runners.first
        extension_id = runner[:extension_id]
        return unless extension_id.is_a?(Integer) && extension_id.positive?

        extensions = Legion::Data::Model::Extension.where(id: extension_id, active: true).all
        return unless extensions.one?

        functions = Legion::Data::Model::Function.where(runner_id: runner[:id], name: function.to_s, active: true).all
        return unless functions.one?

        extension = extensions.first
        components = Legion::Extensions.loaded_extension_modules.select { |component| component.name == extension[:namespace] }
        return unless components.one?

        entry = components.first.runners[runner[:name].to_sym]
        return unless entry.is_a?(Hash) && entry[:runner_module].is_a?(Module)
        return unless entry[:runner_module].name == runner[:namespace]
        return unless entry[:class_methods].is_a?(Hash) && entry[:class_methods].key?(function.to_sym)

        { extension: extension, runner: runner, function: functions.first, runner_module: entry[:runner_module] }
      end

      def verified_request_context_for(source:, context:)
        return {} unless source.to_s == 'api' && context.is_a?(Hash)

        value = context.slice(*VERIFIED_REQUEST_CONTEXT_FIELDS)
        return {} unless value[:principal_authenticated] == true
        return {} unless valid_request_principal?(value[:principal_id]) && value[:principal_id] == value[:originating_principal_id]
        return {} unless value[:principal_type].is_a?(Symbol) && value[:principal_type] == value[:originating_principal_type]
        return {} unless %i[jwt kerberos api].include?(value[:principal_source])

        value
      end

      def valid_request_principal?(value)
        value.is_a?(String) && value.valid_encoding? && !value.strip.empty? && value.bytesize <= 512 && !value.match?(/[[:cntrl:]]/)
      end

      def local_owner_admission_context(function_id:)
        context = Legion::Context.current_task_context
        return unless context.is_a?(Hash) && context[:task_id].is_a?(Integer) && context[:task_id].positive?
        return unless context[:function_id] == function_id && context[:source].to_s == 'api' && context[:local_operation] == true
        return unless context.values_at(:tenant_id, :parent_id, :master_id, :relationship_id, :chain_id, :entry_binding).all?(&:nil?)
        return unless local_process_owner_context?(context: context) || local_verified_owner_context?(context: context)

        context.slice(*LOCAL_OWNER_RESOLVER_FIELDS)
      end

      def local_process_owner_context?(context:)
        context[:principal_type] == :human && context[:principal_source] == :process && context[:operation_owner] == :process &&
          !context.key?(:principal_authenticated) && valid_request_principal?(context[:principal_id])
      end

      def local_verified_owner_context?(context:)
        context[:operation_owner].nil? && verified_request_context_for(source: 'api', context: context).any?
      end

      def admission_hold(reason:)
        { success: false, status: 'task.blocked', reason: reason || :managed_admission_unavailable }
      end

      def admission_target(function_id:)
        return { success: false, reason: :managed_admission_unavailable } unless Legion::Settings[:data][:connected] && defined?(Legion::Data::Model::Function)

        function = Legion::Data::Model::Function[function_id]
        runner = function&.runner
        extension = runner&.extension
        return { success: false, reason: :root_function_unavailable } unless function && runner && extension
        return { success: false, reason: :root_function_unavailable } unless [function, runner, extension].all? { |row| row[:active] == true }

        declaration = Legion::Runner.declared_entry_binding(runner_class: runner[:namespace], function: function[:name])
        return { success: false, reason: :managed_admission_unavailable } unless valid_admission_declaration?(declaration: declaration)

        { success: true, function: function, runner: runner, extension: extension, declaration: declaration }
      end

      def valid_admission_declaration?(declaration:)
        return false unless declaration.is_a?(Hash) && [true, false].include?(declaration[:required]) &&
                            valid_admission_scope_kind?(declaration[:scope_kind])

        named = valid_admission_chain_name?(declaration[:chain_name])
        selected = valid_admission_selector_declaration?(declaration: declaration)
        (named && !selected) || (selected && !named)
      end

      def valid_optional_admission_declaration?(declaration:)
        valid_admission_declaration?(declaration: declaration) && declaration[:required] == false &&
          declaration[:origin_resolver].is_a?(Module) && declaration[:origin_resolver].respond_to?(:resolve_origin)
      end

      def valid_admission_scope_kind?(value)
        (value.is_a?(String) && valid_admission_string?(value)) || (value.is_a?(Symbol) && !value.to_s.empty?)
      end

      def valid_admission_chain_name?(value)
        value.is_a?(String) && valid_admission_string?(value)
      end

      def valid_admission_selector_declaration?(declaration:)
        selector = declaration[:selector]
        chains = declaration[:chains]
        return false unless valid_admission_selector_value?(selector) && chains.is_a?(Hash) && !chains.empty?

        names = chains.keys.map(&:to_s)
        names.uniq.size == names.size && chains.all? { |key, value| valid_admission_selector_value?(key) && valid_admission_chain_name?(value) }
      end

      def valid_admission_resolution?(resolved:, origin:, function_id:, declaration:)
        valid_admission_origin?(origin: origin) && valid_admission_response_shape?(resolved: resolved, declaration: declaration) &&
          valid_admission_identity?(resolved: resolved, origin: origin, function_id: function_id) &&
          valid_admission_commitments?(resolved: resolved) && valid_admission_selector_resolution?(resolved: resolved, declaration: declaration)
      end

      def valid_admission_preparation?(prepared:, origin:, function_id:, declaration:)
        valid_admission_origin?(origin: origin) && valid_admission_preparation_shape?(prepared: prepared, declaration: declaration) &&
          valid_admission_preparation_identity?(prepared: prepared, origin: origin, function_id: function_id) &&
          valid_admission_preparation_commitments?(prepared: prepared) &&
          valid_admission_selector_resolution?(resolved: prepared, declaration: declaration)
      end

      def valid_admission_origin?(origin:)
        origin.is_a?(Hash) && origin.keys.all?(Symbol) && origin.keys.sort == ADMISSION_ORIGIN_FIELDS.sort
      end

      def valid_admission_response_shape?(resolved:, declaration:)
        allowed = ADMISSION_RESOLUTION_FIELDS + ADMISSION_OPTIONAL_FIELDS + Array(admission_selector_field(declaration: declaration))
        resolved.is_a?(Hash) && resolved[:success] == true && (ADMISSION_RESOLUTION_FIELDS - resolved.keys).empty? &&
          (resolved.keys - allowed).empty? &&
          (!ADMISSION_OPTIONAL_FIELDS.intersect?(resolved.keys) || ADMISSION_OPTIONAL_FIELDS.all? { |field| resolved.key?(field) })
      end

      def valid_admission_preparation_shape?(prepared:, declaration:)
        allowed = ADMISSION_PREPARATION_FIELDS + ADMISSION_OPTIONAL_FIELDS + Array(admission_selector_field(declaration: declaration))
        prepared.is_a?(Hash) && prepared[:success] == true && (ADMISSION_PREPARATION_FIELDS - prepared.keys).empty? &&
          (prepared.keys - allowed).empty? &&
          (!ADMISSION_OPTIONAL_FIELDS.intersect?(prepared.keys) || ADMISSION_OPTIONAL_FIELDS.all? { |field| prepared.key?(field) })
      end

      def valid_admission_identity?(resolved:, origin:, function_id:)
        resolved[:root_function_id] == function_id && resolved[:chain_id].is_a?(Integer) && resolved[:chain_id].positive? &&
          valid_admission_reference?(resolved[:invocation_ref]) && canonical_digest?(resolved[:invocation_digest]) &&
          resolved[:invocation_ref] == origin[:invocation_ref] && resolved[:invocation_digest] == origin[:invocation_digest]
      end

      def valid_admission_preparation_identity?(prepared:, origin:, function_id:)
        prepared[:root_function_id] == function_id && valid_admission_reference?(prepared[:invocation_ref]) &&
          canonical_digest?(prepared[:invocation_digest]) && prepared[:invocation_ref] == origin[:invocation_ref] &&
          prepared[:invocation_digest] == origin[:invocation_digest]
      end

      def valid_admission_commitments?(resolved:)
        return false unless valid_admission_string?(resolved[:scope_ref]) && valid_admission_string?(resolved[:idempotency_key])
        return false unless resolved[:tenant_id].nil? || valid_admission_string?(resolved[:tenant_id])
        return false unless canonical_digest?(resolved[:graph_revision])

        !resolved.key?(:request_digest) || (resolved[:request_revision].is_a?(Integer) && resolved[:request_revision].positive? &&
          canonical_digest?(resolved[:request_digest]))
      end

      def valid_admission_preparation_commitments?(prepared:)
        return false unless valid_admission_string?(prepared[:scope_ref]) && valid_admission_string?(prepared[:idempotency_key])
        return false unless prepared[:tenant_id].nil? || valid_admission_string?(prepared[:tenant_id])

        !prepared.key?(:request_digest) || (prepared[:request_revision].is_a?(Integer) && prepared[:request_revision].positive? &&
          canonical_digest?(prepared[:request_digest]))
      end

      def valid_admission_selector_resolution?(resolved:, declaration:)
        selector = admission_selector_field(declaration: declaration)
        return true unless selector

        valid_admission_selector_value?(resolved[selector]) && admission_selector_chain(declaration: declaration, value: resolved[selector])
      end

      def valid_admission_selector_value?(value)
        (value.is_a?(String) && valid_admission_string?(value)) || (value.is_a?(Symbol) && !value.to_s.empty?)
      end

      def admission_selector_field(declaration:)
        selector = declaration[:selector]
        selector&.to_sym
      end

      def admission_chain_name(declaration:, resolved:, args:)
        return declaration[:chain_name] if declaration[:chain_name]

        selector = admission_selector_field(declaration: declaration)
        return if args.key?(selector) || args.key?(selector.to_s)

        admission_selector_chain(declaration: declaration, value: resolved.fetch(selector))
      end

      def admission_selector_chain(declaration:, value:)
        declaration.fetch(:chains).find { |key, _| key.to_s == value.to_s }&.last
      end

      def valid_admission_reference?(value)
        (value.is_a?(Integer) && value.between?(1, 9_223_372_036_854_775_807)) || valid_admission_string?(value)
      end

      def valid_admission_string?(value)
        value.is_a?(String) && value.valid_encoding? && !value.strip.empty? && value.bytesize.between?(1, 256) &&
          !value.match?(/[[:cntrl:]]/)
      end

      def canonical_digest?(value)
        value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
      end

      def admission_target_tenant_matches?(target:, tenant_id:)
        target.values_at(:function, :runner, :extension).all? { |row| row[:tenant_id].nil? || row[:tenant_id] == tenant_id }
      end

      def admission_chain(name:, chain_id:)
        return unless defined?(Legion::Data::Model::Chain)

        chains = Legion::Data::Model::Chain.where(name: name).all
        return unless chains.one?

        chain = chains.first
        chain if (chain_id.nil? || chain[:id] == chain_id) && chain[:active] == true
      end

      def tasker_manager
        return unless Legion::Extensions.const_defined?(:Tasker, false)

        tasker = Legion::Extensions.const_get(:Tasker, false)
        return unless tasker.const_defined?(:Runners, false)

        runners = tasker.const_get(:Runners, false)
        return unless runners.const_defined?(:TaskManager, false)

        manager = runners.const_get(:TaskManager, false)
        manager if manager.respond_to?(:graph_revision)
      end

      def valid_graph_revision?(graph:, expected:)
        graph.is_a?(Hash) && graph[:success] == true && canonical_digest?(graph[:graph_revision]) && graph[:graph_revision] == expected
      end

      def valid_graph_revision_result?(graph:)
        graph.is_a?(Hash) && graph[:success] == true && canonical_digest?(graph[:graph_revision])
      end

      def admission_context(target:, declaration:, chain:, resolved:, **details)
        source, local_owner_context = details.values_at(:source, :local_owner_context)
        binding = {
          chain_id:          chain[:id],
          chain_name:        chain[:name],
          root_function_id:  target.fetch(:function)[:id],
          scope_kind:        declaration[:scope_kind].to_s,
          scope_ref:         resolved[:scope_ref],
          tenant_id:         resolved[:tenant_id],
          graph_revision:    resolved[:graph_revision],
          invocation_ref:    resolved[:invocation_ref],
          invocation_digest: resolved[:invocation_digest]
        }
        selector = admission_selector_field(declaration: declaration)
        binding[selector] = resolved.fetch(selector).to_s if selector
        binding.merge!(resolved.slice(*ADMISSION_OPTIONAL_FIELDS)) if resolved.key?(:request_digest)
        context = { source: source.to_s, tenant_id: resolved[:tenant_id], idempotency_key: resolved[:idempotency_key], entry_binding: binding }
        context.merge!(local_owner_context.slice(*LOCAL_OWNER_FIELDS)) if local_owner_context
        context
      end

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
