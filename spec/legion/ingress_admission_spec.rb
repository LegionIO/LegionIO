# frozen_string_literal: true

require 'spec_helper'
require 'legion/ingress'
require 'legion/extensions/definitions'

RSpec.describe Legion::Ingress, '.with_admission' do
  let(:function_id) { 41 }
  let(:chain_id) { 9 }
  let(:tenant_id) { 'tenant-a' }
  let(:graph_revision) { 'a' * 64 }
  let(:invocation_digest) { 'b' * 64 }
  let(:request_digest) { 'c' * 64 }
  let(:origin) { { invocation_ref: 91, invocation_digest: invocation_digest } }
  let(:args) { { goal: 'review' } }
  let(:receipt) { { success: true, task_id: 88, status: 'task.queued', publication_status: :confirmed } }
  let(:selector_values) { {} }
  let(:declaration_options) do
    { required: true, chain_name: 'owner-review', scope_kind: 'owner' }
  end

  def record(values, **associations)
    object = double(values.fetch(:name, 'record'), **associations)
    allow(object).to receive(:[]) { |key| values[key] }
    object
  end

  before do
    owner = stub_const('BoundAdmissionOwner', Module.new)
    resolved = {
      success:           true,
      invocation_ref:    91,
      invocation_digest: invocation_digest,
      root_function_id:  function_id,
      chain_id:          chain_id,
      graph_revision:    graph_revision,
      scope_ref:         'goal-operation-91',
      tenant_id:         tenant_id,
      idempotency_key:   'owner-stable-key',
      request_revision:  7,
      request_digest:    request_digest
    }.merge(selector_values)
    owner.define_singleton_method(:resolve_origin) do |**fields|
      @received_origin = fields
      resolved.dup
    end
    @owner = owner
    @resolved = resolved
    prepared = resolved.except(:chain_id, :graph_revision)
    owner.define_singleton_method(:prepare_origin) do |**fields|
      @received_preparation = fields
      prepared.dup
    end

    runner_module = stub_const('BoundAdmissionRunner', Module.new)
    runner_module.extend(Legion::Extensions::Definitions)
    runner_module.definition(:advance, entry_binding: declaration_options.merge(origin_resolver: owner))

    extension = record({ id: 3, active: true, tenant_id: nil })
    runner = record({ id: 5, namespace: runner_module.name, active: true, tenant_id: nil }, extension: extension)
    function = record({ id: function_id, name: 'advance', active: true, tenant_id: nil }, runner: runner)
    chain = record({ id: chain_id, name: 'owner-review', active: true })
    expected_function_id = function_id
    function_record = function
    chain_record = chain
    function_model = Class.new
    function_model.define_singleton_method(:[]) { |id| id == expected_function_id ? function_record : nil }
    chain_model = Class.new
    matching_chains = double(all: [chain_record])
    missing_chains = double(all: [])
    chain_model.define_singleton_method(:where) { |name:| name == 'owner-review' ? matching_chains : missing_chains }
    stub_const('Legion::Data::Model::Function', function_model)
    stub_const('Legion::Data::Model::Chain', chain_model)

    task_receipt = receipt
    manager = Module.new
    manager.define_singleton_method(:submit) { |**| task_receipt }
    manager.define_singleton_method(:submit_local_root) { |**| task_receipt }
    runners = Module.new
    runners.const_set(:TaskManager, manager)
    tasker = Module.new
    tasker.const_set(:Runners, runners)
    stub_const('Legion::Extensions::Tasker', tasker)
    @manager = manager
  end

  def admit(**overrides, &)
    Legion::Settings.with_overlay(data: { connected: true }) do
      Legion::TenantContext.with(tenant_id) do
        described_class.with_admission(function_id: function_id, args: args, source: 'owner', origin: origin, **overrides, &)
      end
    end
  end

  def submit_admitted_root(**overrides)
    Legion::Settings.with_overlay(data: { connected: true }) do
      Legion::TenantContext.with(tenant_id) do
        described_class.submit_admitted_root(function_id: function_id, args: args, source: 'owner', origin: origin, **overrides)
      end
    end
  end

  def local_owner_context
    {
      task_id:          73,
      function_id:      function_id,
      source:           'api',
      local_operation:  true,
      principal_id:     'process:owner-key',
      principal_type:   :human,
      principal_source: :process,
      operation_owner:  :process
    }
  end

  def submit_admitted_local_root(context: local_owner_context, **overrides)
    Legion::Settings.with_overlay(data: { connected: true }) do
      Legion::TenantContext.with(tenant_id) do
        invoke = lambda do
          described_class.submit_admitted_local_root(function_id: function_id, args: args, source: 'owner', origin: origin, **overrides)
        end
        context ? Legion::Context.with_task_context(context, &invoke) : invoke.call
      end
    end
  end

  def prepare_admitted_local_root(context: local_owner_context, arguments: args, **overrides)
    Legion::Settings.with_overlay(data: { connected: true }) do
      Legion::TenantContext.with(tenant_id) do
        invoke = lambda do
          described_class.prepare_admitted_local_root(args: arguments, source: 'owner', origin: origin, **overrides)
        end
        context ? Legion::Context.with_task_context(context, &invoke) : invoke.call
      end
    end
  end

  it 'yields only a Tasker-ready persisted binding to the owner submit boundary' do
    context = nil
    received = nil
    expect(Legion::Runner).not_to receive(:run)
    expect(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: tenant_id)
                                                .and_return(success: true, graph_revision: graph_revision)
    allow(@manager).to receive(:submit) { |**fields|
      received = fields
      receipt
    }

    result = admit do |admission|
      context = admission
      @manager.submit(function_id: function_id, args: args, context: admission,
                      idempotency_key: admission.fetch(:idempotency_key))
    end

    expect(result).to eq(receipt)
    expect(@owner.instance_variable_get(:@received_origin)).to include(function_id: function_id, args: args, origin: origin)
    expect(context).to include(source: 'owner', tenant_id: tenant_id, idempotency_key: 'owner-stable-key')
    expect(context.fetch(:entry_binding)).to include(chain_id: chain_id, chain_name: 'owner-review', root_function_id: function_id,
                                                     scope_kind: 'owner', scope_ref: 'goal-operation-91', tenant_id: tenant_id,
                                                     graph_revision: graph_revision, invocation_ref: 91,
                                                     invocation_digest: invocation_digest, request_revision: 7, request_digest: request_digest)
    expect(received).to include(function_id: function_id, args: args, context: context, idempotency_key: 'owner-stable-key')
  end

  it 'delegates an admitted remote root to Tasker exactly once' do
    expect(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: tenant_id)
                                                .and_return(success: true, graph_revision: graph_revision)
    expect(@manager).to receive(:submit).once.with(
      function_id:     function_id,
      args:            args,
      context:         hash_including(source: 'owner', entry_binding: hash_including(chain_id: chain_id)),
      idempotency_key: 'owner-stable-key'
    ).and_return(receipt)

    expect(submit_admitted_root).to eq(receipt)
  end

  context 'with an optional declared local entry binding' do
    let(:tenant_id) { nil }
    let(:declaration_options) do
      { required: false, chain_name: 'owner-review', scope_kind: :owner }
    end

    it 'keeps the declaration available to an owner-only local root admission' do
      expect(described_class.local_operation_entry_binding_allowed?(runner_class: 'BoundAdmissionRunner', function: 'advance')).to be(true)
      expect(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: nil)
                                                  .and_return(success: true, graph_revision: graph_revision)
      expect(@manager).to receive(:submit_local_root).once.with(
        function_id:     function_id,
        args:            args,
        context:         hash_including(source: 'owner', tenant_id: nil, local_operation: true, principal_id: 'process:owner-key',
                                        operation_owner: :process, entry_binding: hash_including(chain_id: chain_id)),
        idempotency_key: 'owner-stable-key'
      ).and_return(receipt)

      expect(submit_admitted_local_root).to eq(receipt)
      expect(@owner.instance_variable_get(:@received_origin)).to include(task_context: include(task_id: 73, function_id: function_id,
                                                                                               principal_id: 'process:owner-key'))
    end

    it 'prepares only a server-derived active binding before the owner freezes its association' do
      expect(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: nil)
                                                  .and_return(success: true, graph_revision: graph_revision)

      receipt = prepare_admitted_local_root

      expect(receipt).to include(success: true, root_function_id: function_id, tenant_id: nil, idempotency_key: 'owner-stable-key')
      expect(receipt.fetch(:entry_binding)).to include(chain_id: chain_id, chain_name: 'owner-review', root_function_id: function_id,
                                                       scope_kind: 'owner', scope_ref: 'goal-operation-91', tenant_id: nil,
                                                       graph_revision: graph_revision)
      expect(@owner.instance_variable_get(:@received_preparation)).to include(
        function_id: function_id, args: args, origin: origin,
        task_context: include(task_id: 73, function_id: function_id, principal_id: 'process:owner-key')
      )
    end

    it 'holds before creation when Tasker has not supplied the local-root operation' do
      @manager.singleton_class.send(:remove_method, :submit_local_root)
      expect(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: nil)
                                                  .and_return(success: true, graph_revision: graph_revision)

      expect(submit_admitted_local_root).to eq(
        success: false, status: 'task.blocked', reason: :managed_admission_unavailable
      )
    end

    it 'refuses an absent local owner context before resolver or graph access' do
      expect(@owner).not_to receive(:resolve_origin)
      expect(@manager).not_to receive(:graph_revision)
      expect(@manager).not_to receive(:submit_local_root)

      expect(submit_admitted_local_root(context: nil)).to eq(
        success: false, status: 'task.blocked', reason: :local_owner_unavailable
      )
      expect(prepare_admitted_local_root(context: nil)).to eq(
        success: false, status: 'task.blocked', reason: :local_owner_unavailable
      )
    end

    context 'with a declared owner selector' do
      let(:declaration_options) do
        { required: false, scope_kind: :project, selector: :request_kind, chains: { construct: 'owner-review' } }
      end
      let(:selector_values) { { request_kind: :construct } }

      it 'returns the resolver-selected active chain without accepting a caller selector' do
        expect(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: nil)
                                                    .and_return(success: true, graph_revision: graph_revision)

        receipt = prepare_admitted_local_root

        expect(receipt.fetch(:entry_binding)).to include(scope_kind: 'project', request_kind: 'construct', chain_id: chain_id)
      end

      it 'holds a caller selector before graph access' do
        expect(@manager).not_to receive(:graph_revision)

        expect(prepare_admitted_local_root(arguments: { request_kind: :construct })).to eq(
          success: false, status: 'task.blocked', reason: :managed_admission_unavailable
        )
      end
    end
  end

  it 'runs only a reopened local bound root with the normal relationship check enabled' do
    local_context = {
      task_id:          83,
      function_id:      function_id,
      function:         'advance',
      runner_class:     'BoundAdmissionRunner',
      tenant_id:        tenant_id,
      chain_id:         chain_id,
      local_operation:  true,
      entry_binding:    { chain_id: chain_id },
      principal_id:     'process:admitted-owner',
      principal_type:   :human,
      principal_source: :process,
      operation_owner:  :process
    }
    allow(Legion::Runner::Status).to receive(:local_bound_source_context).with(task_id: 83, args: args).and_return(local_context)
    allow(described_class).to receive(:extension_dispatch_allowed?).with('BoundAdmissionRunner').and_return(true)
    result = { success: true, status: 'task.completed', task_id: 83 }
    expect(Legion::Runner).to receive(:run).with(
      runner_class:     'BoundAdmissionRunner',
      function:         'advance',
      task_id:          83,
      args:             args,
      check_subtask:    true,
      generate_task:    false,
      local_bound_task: true,
      source:           'owner',
      function_id:      function_id,
      tenant_id:        tenant_id,
      chain_id:         chain_id,
      local_operation:  true,
      entry_binding:    { chain_id: chain_id },
      principal_id:     'process:admitted-owner',
      principal_type:   :human,
      principal_source: :process,
      operation_owner:  :process
    ).and_return(result)

    expect(described_class.run_admitted_local_root(task_id: 83, args: args)).to eq(result)
  end

  it 'refuses an unavailable local bound root before Runner execution' do
    allow(Legion::Runner::Status).to receive(:local_bound_source_context).with(task_id: 83, args: args).and_return(nil)
    expect(Legion::Runner).not_to receive(:run)

    expect(described_class.run_admitted_local_root(task_id: 83, args: args)).to eq(
      success: false, status: 'task.blocked', reason: :local_root_unavailable
    )
  end

  it 'holds a stale resolver graph commitment before the owner can submit' do
    stale = @resolved.merge(graph_revision: 'd' * 64)
    @owner.define_singleton_method(:resolve_origin) { |**| stale.dup }
    expect(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: tenant_id)
                                                .and_return(success: true, graph_revision: graph_revision)
    expect(@manager).not_to receive(:submit)

    result = admit { |context| @manager.submit(function_id: function_id, args: args, context: context, idempotency_key: 'owner-stable-key') }

    expect(result).to eq(success: false, status: 'task.blocked', reason: :graph_revision_unavailable)
  end

  it 'holds forged caller origin fields before graph lookup or submission' do
    forged = origin.merge(invocation_digest: 'e' * 64)
    expect(@manager).not_to receive(:graph_revision)
    expect(@manager).not_to receive(:submit)

    result = Legion::Settings.with_overlay(data: { connected: true }) do
      Legion::TenantContext.with(tenant_id) do
        described_class.with_admission(function_id: function_id, args: args, source: 'owner', origin: forged) { raise 'must not submit' }
      end
    end

    expect(result).to eq(success: false, status: 'task.blocked', reason: :managed_admission_unavailable)
  end

  it 'refuses unbounded resolver fields before graph lookup or submission' do
    unbounded = @resolved.merge(untrusted: 'caller-selected')
    @owner.define_singleton_method(:resolve_origin) { |**| unbounded.dup }
    expect(@manager).not_to receive(:graph_revision)
    expect(@manager).not_to receive(:submit)

    result = admit { raise 'must not submit' }

    expect(result).to eq(success: false, status: 'task.blocked', reason: :managed_admission_unavailable)
  end

  it 'does not let an API caller use the owner admission boundary' do
    expect(@manager).not_to receive(:graph_revision)
    expect(@manager).not_to receive(:submit)

    result = Legion::Settings.with_overlay(data: { connected: true }) do
      Legion::TenantContext.with(tenant_id) do
        described_class.with_admission(function_id: function_id, args: args, source: 'api', origin: origin) { raise 'must not submit' }
      end
    end

    expect(result).to eq(success: false, status: 'task.blocked', reason: :managed_admission_unavailable)
  end

  context 'with a declared selector and chain map' do
    let(:declaration_options) do
      { required: true, scope_kind: :project, selector: :request_kind, chains: { construct: 'owner-review' } }
    end
    let(:selector_values) { { request_kind: :construct } }

    it 'normalizes scope and persists the resolver-selected declared chain' do
      allow(@manager).to receive(:graph_revision).with(chain_id: chain_id, tenant_id: tenant_id)
                                                 .and_return(success: true, graph_revision: graph_revision)
      context = nil

      result = admit do |admission|
        context = admission
        @manager.submit(function_id: function_id, args: args, context: admission,
                        idempotency_key: admission.fetch(:idempotency_key))
      end

      expect(result).to eq(receipt)
      expect(context.fetch(:entry_binding)).to include(chain_name: 'owner-review', scope_kind: 'project', request_kind: 'construct')
    end

    it 'refuses a caller-selected selector before Tasker submission' do
      expect(@manager).not_to receive(:graph_revision)
      expect(@manager).not_to receive(:submit)

      result = Legion::Settings.with_overlay(data: { connected: true }) do
        Legion::TenantContext.with(tenant_id) do
          described_class.with_admission(function_id: function_id, args: { request_kind: :construct }, source: 'owner', origin: origin) do
            raise 'must not submit'
          end
        end
      end

      expect(result).to eq(success: false, status: 'task.blocked', reason: :managed_admission_unavailable)
    end
  end
end
