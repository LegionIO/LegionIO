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
