# frozen_string_literal: true

require 'digest/sha2'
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
      TERMINAL_OUTCOME_STATUSES = %w[task.completed task.failed task.exception].freeze
      LOCAL_BOUND_OWNER_FIELDS = %i[
        principal_id principal_type originating_principal_id originating_principal_type principal_source principal_authenticated operation_owner
      ].freeze

      extend Legion::Logging::Helper
      extend Legion::Transport::Task::Protocol::Helper

      def self.stopped_status(task_id:, **)
        return if task_id.nil? || !Legion::Settings[:data][:connected]

        task = Legion::Data::Model::Task[task_id]
        stop_reason(task: task, **) if task
      end

      def self.stop_reason(task:, token: nil, **scope)
        return 'task.cancelled' if task[:cancelled_at]

        claim = committed_execution_claim(task: task)
        return 'task.skipped' if claim == :invalid
        return 'task.skipped' if claim && !execution_claim_matches?(claim: claim, task: task, token: token, scope: scope)
        return 'task.skipped' if task[:execution_token] && task[:execution_token] != token
        return 'task.skipped' if task[:attempt_id] && task[:attempt_id].to_s != scope[:attempt_id].to_s
        return 'task.skipped' if task[:tenant_id] && scope[:tenant_id] && task[:tenant_id] != scope[:tenant_id]
        return unless task_terminal_status?(status: task[:status])

        # A duplicate delivery did not perform the previously completed work.
        %w[task.completed complete completed].include?(task[:status]) ? 'task.skipped' : task[:status]
      end
      private_class_method :stop_reason

      def self.verified_entry_binding(task_context:)
        return unless task_context.is_a?(Hash) && task_context[:entry_binding].is_a?(Hash)
        return unless Legion::Settings[:data][:connected] && defined?(Legion::TenantContext) && defined?(Legion::Data::Model::Chain)

        tenant = Legion::TenantContext.current
        return if tenant.nil? || task_context[:tenant_id] != tenant

        task = Legion::Data::Model::Task.where(id: task_context[:task_id], tenant_id: tenant).first
        return unless task
        return unless task[:idempotency_key].is_a?(String) && !task[:idempotency_key].empty?

        payload = task_payload(value: task[:payload])
        return unless payload.is_a?(Hash) && payload[:options].is_a?(Hash) && payload[:message_type]

        binding = payload[:entry_binding]
        return unless binding.is_a?(Hash) && binding == task_payload(value: task_context[:entry_binding])
        return unless valid_binding_identity?(binding: binding, task: task, task_context: task_context, options: payload[:options])

        freeze_task_metadata(value: binding)
      rescue Legion::JSON::ParseError
        nil
      end

      def self.verified_managed_execution_context(task_context:, args:)
        return unless task_context.is_a?(Hash) && args.is_a?(Hash)
        return unless Legion::Settings[:data][:connected]
        return unless task_context[:task_id].is_a?(Integer) && task_context[:task_id].positive?
        return unless task_context[:function_id].is_a?(Integer) && task_context[:function_id].positive?

        task = Legion::Data::Model::Task[task_context[:task_id]]
        return unless task && task[:function_id] == task_context[:function_id] && task[:tenant_id] == task_context[:tenant_id]

        payload = bound_task_payload(task: task)
        return unless payload

        binding = payload[:entry_binding]
        if task_context.key?(:entry_binding) && !(task_context[:entry_binding].is_a?(Hash) && binding == task_payload(value: task_context[:entry_binding]))
          return
        end
        return unless canonical_args_match?(task: task, options: payload[:options], args: args)
        return unless valid_binding_identity?(binding: binding, task: task, task_context: task_context, options: payload[:options])

        freeze_task_metadata(value: binding)
      rescue Legion::JSON::ParseError
        nil
      end

      def self.managed_task?(task_id:)
        return false unless task_id.is_a?(Integer) && task_id.positive? && Legion::Settings[:data][:connected]

        task = Legion::Data::Model::Task[task_id]
        !bound_task_payload(task: task).nil? if task
      rescue Sequel::Error, Legion::JSON::ParseError
        false
      end

      # A local-only bound root has no remote delivery to claim. It may execute
      # only after the host reopens the persisted root and proves its active
      # destination, exact arguments, and complete graph binding.
      def self.local_bound_source_context(task_id:, args:, **)
        return unless valid_local_bound_source_input?(task_id: task_id, args: args)

        task = Legion::Data::Model::Task[task_id]
        binding = local_bound_binding(task: task)
        return unless local_bound_task_matches?(task: task, binding: binding, args: args)

        target = local_bound_target(task: task, local_only: false)
        owner = local_bound_owner_context(task: task)
        return unless target && owner && local_bound_chain?(binding: binding)

        local_bound_context(task: task, binding: binding, target: target, owner: owner)
      rescue Sequel::Error, Legion::JSON::ParseError
        nil
      end

      # Tasker persists a local relationship child with the same complete
      # binding as its parent and an explicit local delivery marker. Reopen it
      # before execution; no incoming queue/body metadata can select it.
      def self.local_bound_child_context(task_id:, args:, **)
        return unless valid_local_bound_source_input?(task_id: task_id, args: args)

        task = Legion::Data::Model::Task[task_id]
        payload = local_bound_child_payload(task: task)
        owner = local_bound_owner_context(task: task)
        return unless payload && owner && local_bound_child_matches?(task: task, payload: payload, args: args, owner: owner)

        target = local_bound_target(task: task, local_only: false)
        return unless target && local_bound_chain?(binding: payload.fetch(:entry_binding))

        local_bound_context(task: task, binding: payload.fetch(:entry_binding), target: target, owner: owner).merge(
          parent_id:       task[:parent_id],
          master_id:       task[:master_id],
          relationship_id: task[:relationship_id]
        )
      rescue Sequel::Error, Legion::JSON::ParseError
        nil
      end

      def self.valid_binding_identity?(binding:, task:, task_context:, options:)
        fields = %i[chain_id chain_name root_function_id scope_kind scope_ref tenant_id graph_revision]
        return false unless fields.all? { |field| binding.key?(field) && !binding[field].nil? }
        return false unless binding[:tenant_id] == task[:tenant_id] && options[:tenant_id] == task[:tenant_id]
        return false unless options[:chain_id] == binding[:chain_id]
        return false if task_context[:chain_id] && task_context[:chain_id] != binding[:chain_id]
        return false if task_context[:function_id] && task_context[:function_id] != task[:function_id]
        return false if options[:function_id] && options[:function_id] != task[:function_id]
        return false unless binding[:chain_name].is_a?(String) && !binding[:chain_name].empty?
        return false unless binding[:graph_revision].is_a?(String) && !binding[:graph_revision].empty?

        return false unless matching_task_lineage?(task: task, task_context: task_context, options: options)

        function = Legion::Data::Model::Function.where(id: task[:function_id]).first
        return false unless function && function[:name] == task_context[:function].to_s

        runner = Legion::Data::Model::Runner.where(id: function[:runner_id]).first
        return false unless runner && runner[:namespace] == task_context[:runner_class].to_s

        chains = Legion::Data::Model::Chain.where(id: binding[:chain_id], name: binding[:chain_name]).all
        chains.one? && Legion::Data::Model::Function.where(id: binding[:root_function_id]).any?
      end
      private_class_method :valid_binding_identity?

      def self.matching_task_lineage?(task:, task_context:, options:)
        %i[task_id parent_id master_id relationship_id].each do |field|
          actual = field == :task_id ? task[:id] : task[field]
          return false if options.key?(field) && options[field] != actual
          return false if task_context.key?(field) && task_context[field] != actual
        end
        return false if task[:execution_token] && task[:execution_token] != task_context[:execution_token]
        return false if task[:attempt_id] && task[:attempt_id].to_s != task_context[:attempt_id].to_s

        true
      end
      private_class_method :matching_task_lineage?

      def self.canonical_args_match?(task:, options:, args:)
        options[:args] == task_payload(value: args) && task_payload(value: task[:function_args]) == options[:args]
      end
      private_class_method :canonical_args_match?

      def self.task_payload(value:)
        return Legion::JSON.load(value) if value.is_a?(String)

        Legion::JSON.load(Legion::JSON.dump(value)) if value.is_a?(Hash)
      end
      private_class_method :task_payload

      def self.local_bound_binding(task:)
        payload = task_payload(value: task[:payload])
        return unless payload.is_a?(Hash) && payload[:entry_binding].is_a?(Hash)

        binding = payload[:entry_binding]
        required = %i[chain_id chain_name root_function_id scope_kind scope_ref tenant_id graph_revision]
        return unless (required - binding.keys).empty?
        return unless %i[chain_id root_function_id].all? { |key| binding[key].is_a?(Integer) && binding[key].positive? }
        return unless %i[chain_name scope_kind scope_ref].all? { |key| binding[key].is_a?(String) && !binding[key].strip.empty? }
        return unless binding[:graph_revision].is_a?(String) && binding[:graph_revision].match?(/\A[0-9a-f]{64}\z/)

        return binding if payload.keys == [:entry_binding]
        return unless local_bound_canonical_root_matches?(task: task, payload: payload, binding: binding)

        binding
      end
      private_class_method :local_bound_binding

      def self.local_bound_canonical_root_matches?(task:, payload:, binding:)
        options = payload[:options]
        return false unless %w[dynamic local].include?(payload[:message_type]) && options.is_a?(Hash)
        return false unless options[:local_operation] == true
        return false unless options[:function_id] == task[:function_id] && options[:tenant_id] == task[:tenant_id]
        return false unless options[:chain_id] == binding[:chain_id] && options[:args] == task_payload(value: task[:function_args])
        return false unless options.values_at(:parent_id, :master_id, :relationship_id).all?(&:nil?)
        return false unless options.values_at(:exchange, :routing_key, :runner_routing_key).all?(&:nil?)

        payload.keys.all? { |key| %i[message_type options entry_binding target_revision].include?(key) }
      end
      private_class_method :local_bound_canonical_root_matches?

      def self.valid_local_bound_source_input?(task_id:, args:)
        task_id.is_a?(Integer) && task_id.positive? && args.is_a?(Hash) && Legion::Settings[:data][:connected]
      end
      private_class_method :valid_local_bound_source_input?

      def self.local_bound_task_matches?(task:, binding:, args:)
        task && binding && task[:parent_id].nil? && task[:relationship_id].nil? && task[:status] == 'task.queued' &&
          task_payload(value: task[:function_args]) == task_payload(value: args) &&
          binding[:root_function_id] == task[:function_id] && binding[:tenant_id] == task[:tenant_id]
      end
      private_class_method :local_bound_task_matches?

      def self.local_bound_target(task:, local_only: true)
        function = Legion::Data::Model::Function[task[:function_id]]
        runner = function&.runner
        extension = runner&.extension
        return unless function && runner && extension
        return unless [function, runner, extension].all? { |row| row[:active] == true }
        return unless !local_only || function[:remote_invocable] == false
        return unless function[:name].is_a?(String) && runner[:namespace].is_a?(String) && !runner[:namespace].empty?

        { function: function, runner: runner }
      end
      private_class_method :local_bound_target

      def self.local_bound_chain?(binding:)
        Legion::Data::Model::Chain.where(id: binding[:chain_id], name: binding[:chain_name], active: true).all.one?
      end
      private_class_method :local_bound_chain?

      def self.local_bound_context(task:, binding:, target:, owner:)
        function, runner = target.values_at(:function, :runner)
        {
          task_id:         task[:id],
          function_id:     function[:id],
          function:        function[:name],
          runner_class:    runner[:namespace],
          tenant_id:       task[:tenant_id],
          chain_id:        binding[:chain_id],
          local_operation: true,
          entry_binding:   freeze_task_metadata(value: binding)
        }.merge(owner)
      end
      private_class_method :local_bound_context

      def self.local_bound_owner_context(task:)
        payload = task_payload(value: task[:payload])
        options = payload&.[](:options)
        return unless options.is_a?(Hash)

        owner = normalized_local_bound_owner(value: options.slice(*LOCAL_BOUND_OWNER_FIELDS))
        return unless valid_local_bound_owner?(owner: owner)

        freeze_task_metadata(value: owner)
      end
      private_class_method :local_bound_owner_context

      def self.normalized_local_bound_owner(value:)
        return unless value.is_a?(Hash)

        owner = value.dup
        owner[:principal_type] = local_human_type(value: owner[:principal_type])
        return unless owner[:principal_type]

        if owner.key?(:originating_principal_type)
          owner[:originating_principal_type] = local_human_type(value: owner[:originating_principal_type])
          return unless owner[:originating_principal_type]
        end
        owner[:principal_source] = local_owner_source(value: owner[:principal_source])
        return unless owner[:principal_source]

        if owner.key?(:operation_owner)
          owner[:operation_owner] = local_process_owner(value: owner[:operation_owner])
          return unless owner[:operation_owner]
        end
        owner
      end
      private_class_method :normalized_local_bound_owner

      def self.local_human_type(value:)
        :human if [:human, 'human'].include?(value)
      end
      private_class_method :local_human_type

      def self.local_owner_source(value:)
        return :process if [:process, 'process'].include?(value)
        return :jwt if [:jwt, 'jwt'].include?(value)
        return :kerberos if [:kerberos, 'kerberos'].include?(value)

        :api if [:api, 'api'].include?(value)
      end
      private_class_method :local_owner_source

      def self.local_process_owner(value:)
        :process if [:process, 'process'].include?(value)
      end
      private_class_method :local_process_owner

      def self.valid_local_bound_owner?(owner:)
        local_process_owner?(owner: owner) || local_verified_owner?(owner: owner)
      end
      private_class_method :valid_local_bound_owner?

      def self.local_process_owner?(owner:)
        owner.keys.sort == %i[operation_owner principal_id principal_source principal_type] && owner[:principal_type] == :human &&
          owner[:principal_source] == :process && owner[:operation_owner] == :process && valid_local_owner_id?(owner[:principal_id])
      end
      private_class_method :local_process_owner?

      def self.local_verified_owner?(owner:)
        required = %i[principal_id principal_type originating_principal_id originating_principal_type principal_source principal_authenticated]
        owner.keys.sort == required.sort && owner[:principal_authenticated] == true && owner[:principal_type] == :human &&
          owner[:originating_principal_type] == :human && owner[:principal_id] == owner[:originating_principal_id] &&
          %i[jwt kerberos api].include?(owner[:principal_source]) && valid_local_owner_id?(owner[:principal_id])
      end
      private_class_method :local_verified_owner?

      def self.valid_local_owner_id?(value)
        value.is_a?(String) && value.valid_encoding? && !value.strip.empty? && value.bytesize <= 512 && !value.match?(/[[:cntrl:]]/)
      end
      private_class_method :valid_local_owner_id?

      def self.local_bound_child_payload(task:)
        payload = task_payload(value: task&.[](:payload))
        return unless payload.is_a?(Hash) && payload[:message_type] == 'local' && payload[:entry_binding].is_a?(Hash)
        return unless payload[:relationship_snapshot].is_a?(Hash) && payload[:target_revision].is_a?(String)
        return unless payload[:child_index].is_a?(Integer) && payload[:child_index] >= 0

        options = payload[:options]
        return unless options.is_a?(Hash) && options[:local_operation] == true
        return unless options.values_at(:exchange, :routing_key, :runner_routing_key).all?(&:nil?)

        payload
      end
      private_class_method :local_bound_child_payload

      def self.local_bound_child_matches?(task:, payload:, args:, owner:)
        binding = payload.fetch(:entry_binding)
        options = payload.fetch(:options)
        return false unless task && task[:status] == 'task.queued' && task[:parent_id].is_a?(Integer) && task[:relationship_id].is_a?(Integer)
        return false unless task_payload(value: task[:function_args]) == task_payload(value: args) && options[:args] == task_payload(value: args)
        return false unless options.values_at(:function_id, :tenant_id, :chain_id) == [task[:function_id], task[:tenant_id], binding[:chain_id]]
        return false unless options.values_at(:parent_id, :master_id, :relationship_id) ==
                            [task[:parent_id], task[:master_id], task[:relationship_id]]
        return false unless binding[:tenant_id] == task[:tenant_id]

        local_bound_child_parent_matches?(task: task, binding: binding, snapshot: payload.fetch(:relationship_snapshot), owner: owner)
      end
      private_class_method :local_bound_child_matches?

      def self.local_bound_child_parent_matches?(task:, binding:, snapshot:, owner:)
        parent = Legion::Data::Model::Task[task[:parent_id]]
        root = Legion::Data::Model::Task[task[:master_id]]
        relationship = Legion::Data::Model::Relationship[task[:relationship_id]]
        return false unless parent && root && relationship && parent[:status] == 'task.completed' && parent[:tenant_id] == task[:tenant_id]
        return false unless root[:parent_id].nil? && root[:relationship_id].nil? && root[:tenant_id] == task[:tenant_id]
        return false unless root[:function_id] == binding[:root_function_id] && local_bound_binding(task: root) == binding
        return false unless local_bound_owner_context(task: root) == owner
        return false unless [relationship[:chain_id], relationship[:trigger_id], relationship[:action_id], relationship[:active],
                             relationship[:status], relationship[:relationship_type]] ==
                            [binding[:chain_id], parent[:function_id], task[:function_id], true, 'active', 'chain']

        relationship_config_matches?(relationship: relationship, snapshot: snapshot)
      end
      private_class_method :local_bound_child_parent_matches?

      def self.relationship_config_matches?(relationship:, snapshot:)
        fields = %i[id chain_id trigger_id action_id name conditions transformation engine delay allow_new_chains active status relationship_type options debug]
        snapshot.slice(*fields) == relationship.values.slice(*fields)
      end
      private_class_method :relationship_config_matches?

      def self.committed_execution_claim(task:)
        payload = canonical_task_payload(task: task)
        return unless payload&.key?(:execution)

        execution = payload[:execution]
        return :invalid unless execution.is_a?(Hash) && [execution[:attempt_id], execution[:execution_token]].all? do |value|
          value.is_a?(String) && !value.empty?
        end

        execution
      end
      private_class_method :committed_execution_claim

      def self.execution_claim_matches?(claim:, task:, token:, scope:)
        claim[:execution_token] == token && claim[:attempt_id] == scope[:attempt_id] &&
          task[:tenant_id] == scope[:tenant_id] && task[:function_id] == scope[:function_id]
      end
      private_class_method :execution_claim_matches?

      def self.freeze_task_metadata(value:)
        case value
        when Hash then value.to_h { |key, item| [key, freeze_task_metadata(value: item)] }.freeze
        when Array then value.map { |item| freeze_task_metadata(value: item) }.freeze
        when String then value.dup.freeze
        else value
        end
      end
      private_class_method :freeze_task_metadata

      def self.update(task_id:, status: 'task.completed', **)
        log.debug "[Status] transition task_id=#{task_id} -> #{status}"
        return if status.nil?

        if Legion::Settings[:data][:connected]
          update_db(task_id: task_id, status: status, **)
        else
          update_rmq(task_id: task_id, status: status, **)
        end
      end

      def self.fail_queued_publication(task_id:, **)
        task = Legion::Data::Model::Task[task_id]
        return { changed: false, status: 'task.skipped' } unless task

        write_status(task: task, status: 'task.failed', tenant_id: task[:tenant_id], function_id: task[:function_id], skip_if_queued: true)
      rescue Sequel::Error, IOError, SystemCallError, Timeout::Error => e
        handle_exception(e, level: :warn, operation: :fail_queued_publication, task_id: task_id)
        { changed: false, status: 'task.skipped' }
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
        scope = { token: token, tenant_id: opts[:tenant_id], attempt_id: opts[:attempt_id] || opts.dig(:runner_outcome, :attempt_id),
                  function_id: opts[:function_id] }
        stopped = stop_reason(task: task, **scope)
        return { changed: false, status: stopped } if stopped

        if status == 'task.skipped' && opts[:skip_if_queued] == true
          return { changed: false, status: 'task.skipped' } unless task[:tenant_id] == scope[:tenant_id]
          return { changed: false, status: task[:status] } unless task[:status] == 'task.queued'
        end

        changes = opts.slice(:payload, :function_args)
        canonical_payload = canonical_task_payload(task: task)
        receipt = terminal_outcome_receipt(task: task, status: status, scope: scope, options: opts)
        if receipt
          changes[:payload] = payload_with_outcome_receipt(saved: canonical_payload, value: changes[:payload], receipt: receipt)
        elsif canonical_payload && changes.key?(:payload)
          changes[:payload] = preserved_binding_payload(saved: canonical_payload, value: changes[:payload])
        end
        result = opts[:results]
        changes[:results] = result if result.is_a?(Hash) && !Legion::TaskOutcomeObserver.private_outcome?(payload: result)
        changes.transform_values! { |value| value.is_a?(String) ? value : Legion::JSON.dump(value) }
        changes[:status] = status
        selected = task.values.slice(:id, :status, :cancelled_at, :execution_token, :attempt_id, :tenant_id, :function_id)
        selected[:payload] = task[:payload] if canonical_payload
        unless Legion::Data::Model::Task.where(selected).update(changes).positive?
          current = Legion::Data::Model::Task[task[:id]]
          reason = current ? stop_reason(task: current, **scope) : nil
          return { changed: false, status: reason || 'task.skipped' }
        end

        task.values.merge!(changes)
        task
      end
      private_class_method :write_status

      def self.persisted_outcome_receipt(task:, status:, **)
        return unless task.is_a?(Sequel::Model) && terminal_outcome_status?(status: status) && task[:status] == status

        payload = canonical_task_payload(task: task)
        execution = committed_execution_claim(task: task)
        return unless payload && execution.is_a?(Hash)

        receipt = terminal_outcome_receipt_for(task: task, status: status, execution: execution)
        receipt if payload[:outcome_event] == receipt
      end

      def self.terminal_outcome_receipt(task:, status:, scope:, options:, **)
        return unless terminal_outcome_status?(status: status) && options[:runner_outcome].is_a?(Hash)

        execution = committed_execution_claim(task: task)
        return unless execution.is_a?(Hash) && execution_claim_matches?(claim: execution, task: task, token: scope[:token], scope: scope)

        terminal_outcome_receipt_for(task: task, status: status, execution: execution)
      end
      private_class_method :terminal_outcome_receipt

      def self.terminal_outcome_receipt_for(task:, status:, execution:)
        attempt_id = execution[:attempt_id]
        return unless attempt_id.is_a?(String) && attempt_id.ascii_only? && attempt_id.match?(/\A[A-Za-z0-9_.:-]{1,128}\z/)

        scope_sha256 = task_scope_sha256(task: task)
        reference = { task_id: task[:id], attempt_id: attempt_id.dup.freeze, scope_sha256: scope_sha256 }.freeze
        event_id = Digest::SHA256.hexdigest(Legion::JSON.dump([scope_sha256, task[:id], attempt_id, status]))
        { event_id: event_id.freeze, task_reference: reference, status: status.dup.freeze }.freeze
      end
      private_class_method :terminal_outcome_receipt_for

      def self.task_scope_sha256(task:)
        data = Legion::Settings[:data]
        credentials = data[:creds]
        database = credentials.is_a?(Hash) ? credentials[:database] : nil
        Digest::SHA256.hexdigest(Legion::JSON.dump([data[:adapter].to_s, database.to_s, task[:tenant_id].to_s]))
      end
      private_class_method :task_scope_sha256

      def self.terminal_outcome_status?(status:)
        TERMINAL_OUTCOME_STATUSES.include?(status)
      end
      private_class_method :terminal_outcome_status?

      def self.bound_task_payload(task:)
        saved = canonical_task_payload(task: task)
        saved if saved.is_a?(Hash) && saved[:entry_binding].is_a?(Hash) && saved[:options].is_a?(Hash) && saved[:message_type]
      rescue Legion::JSON::ParseError
        nil
      end
      private_class_method :bound_task_payload

      def self.canonical_task_payload(task:)
        saved = task_payload(value: task[:payload])
        saved if saved.is_a?(Hash) && saved[:options].is_a?(Hash) && saved[:message_type]
      rescue Legion::JSON::ParseError
        nil
      end
      private_class_method :canonical_task_payload

      def self.preserved_binding_payload(saved:, value:)
        replacement = task_payload(value: value)
        raise ArgumentError, 'bound task payload must remain an object' unless replacement.is_a?(Hash)

        %i[entry_binding message_type options publication execution outcome_event].each do |field|
          next unless replacement.key?(field)
          next if replacement[field] == saved[field]

          raise ArgumentError, "bound task #{field} cannot be replaced by a status update"
        end
        saved.merge(replacement)
      end
      private_class_method :preserved_binding_payload

      def self.payload_with_outcome_receipt(saved:, value:, receipt:)
        payload = value ? preserved_binding_payload(saved: saved, value: value) : saved
        existing = payload[:outcome_event]
        raise ArgumentError, 'terminal outcome receipt cannot be replaced by a status update' if existing && existing != receipt

        payload.merge(outcome_event: receipt)
      end
      private_class_method :payload_with_outcome_receipt

      def self.generate_task_id(runner_class:, function:, status: 'task.queued', **opts)
        log.debug "[Status] generate_task_id: #{runner_class}##{function} status=#{status}"
        return nil unless Legion::Settings[:data][:connected]

        payload = opts[:payload]
        if (opts[:entry_binding] || opts['entry_binding']).is_a?(Hash) ||
           (payload.is_a?(Hash) && (payload[:entry_binding] || payload['entry_binding']).is_a?(Hash))
          raise ArgumentError, 'bound task creation requires native admission custody'
        end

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
