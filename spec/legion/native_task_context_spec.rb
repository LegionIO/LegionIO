# frozen_string_literal: true

require 'spec_helper'
require 'legion/tenant_context'
require 'timeout'
require_relative '../support/native_workflow_fixture'

RSpec.describe 'Native task context binding projection' do
  include NativeWorkflowFixture

  before { build_native_workflow_database }
  after { close_native_workflow_database }
  around { |example| Legion::Settings.with_overlay(data: { connected: true }) { example.run } }

  def saved_intent(tenant: 'tenant-one')
    chain = Legion::Data::Model::Chain.create(name: "chain-#{tenant}")
    source, target = Legion::Data::Model::Function.order(:id).all
    binding = { chain_id: chain.id, chain_name: chain[:name], root_function_id: source.id, scope_kind: 'application',
                scope_ref: "app-#{tenant}", tenant_id: tenant, graph_revision: 'graph-revision',
                request_revision: 'immutable-request-one', request_digest: 'd' * 64, owner_commitment: { revision: 'keep-me' } }
    options = { chain_id: chain.id, tenant_id: tenant, function_id: target.id,
                runner_class: 'Native::Target::Jobs', function: 'finish', args: { material: 'one' } }
    task = Legion::Data::Model::Task.create(function_id: target.id, tenant_id: tenant, idempotency_key: "saved-#{tenant}",
                                            payload: Legion::JSON.dump({ message_type: 'dynamic', options: options, entry_binding: binding }))
    [task, options.merge(task_id: task.id, entry_binding: binding), binding]
  end

  it 'projects only matching persisted canonical custody with flat immutable owner commitments' do
    task, message, binding = saved_intent
    Legion::TenantContext.with('tenant-one') do
      Legion::Context.with_task_context(message) do
        context = Legion::Context.current_task_context
        expect(context[:entry_binding]).to eq(binding)
        expect(context[:entry_binding]).to be_frozen
        expect(context[:entry_binding][:owner_commitment]).to be_frozen
        expect(context[:function_id]).to eq(task[:function_id])
        expect(context[:entry_binding][:root_function_id]).not_to eq(context[:function_id])
      end
    end
    expect(Legion::Context.current_task_context).to be_nil
  end

  it 'refuses business replacement, wrong invocation, wrong tenant and missing durable envelope' do
    task, message, = saved_intent
    Legion::TenantContext.with('tenant-one') do
      [message.merge(entry_binding: message[:entry_binding].merge(scope_ref: 'replacement')),
       message.merge(runner_class: 'Another::Jobs'), message.merge(function: 'another'), message.merge(tenant_id: 'another')].each do |forged|
        Legion::Context.with_task_context(forged) { expect(Legion::Context.current_task_context).not_to have_key(:entry_binding) }
      end
      Legion::Data::Model::Task.where(id: task.id).update(payload: Legion::JSON.dump({ entry_binding: message[:entry_binding] }))
      Legion::Context.with_task_context(message) { expect(Legion::Context.current_task_context).not_to have_key(:entry_binding) }
    end
  end

  it 'keeps genuine ordinary unbound task creation independent of project and GAIA' do
    result = Legion::Runner::Status.generate_task_id(runner_class: 'Native::Target::Jobs', function: :finish)
    expect(result).to include(success: true)
    expect(Legion::Data::Model::Task.where(id: result[:task_id]).first[:payload]).to be_nil
    expect do
      Legion::Runner::Status.generate_task_id(runner_class: 'Native::Target::Jobs', function: :finish,
                                              payload: { entry_binding: { scope_ref: 'business-json' } })
    end.to raise_error(ArgumentError, /native admission custody/)
  end

  it 'preserves binding, canonical envelope and publication evidence on status payload updates' do
    task, message, binding = saved_intent
    payload = Legion::JSON.load(task[:payload]).merge(publication: { accepted: true, status: 'accepted', message_id: 'original' })
    Legion::Data::Model::Task.where(id: task.id).update(payload: Legion::JSON.dump(payload))
    updated = Legion::Runner::Status.update_db(task_id: task.id, tenant_id: 'tenant-one', status: 'task.running', payload: { note: 'new' })
    expect(updated[:status]).to eq('task.running')
    stored = Legion::JSON.load(Legion::Data::Model::Task.where(id: task.id).first[:payload])
    expect(stored).to include(entry_binding: binding, options: payload[:options], publication: payload[:publication], note: 'new')
    expect do
      Legion::Runner::Status.update_db(task_id: task.id, tenant_id: 'tenant-one', status: 'task.completed',
                                       payload: { entry_binding: message[:entry_binding].merge(request_revision: 'different') })
    end.to raise_error(ArgumentError, /cannot be replaced/)
    expect(Legion::Data::Model::Task.where(id: task.id).first[:status]).to eq('task.running')
  end

  it 'restores independent concurrent native tenant contexts without a parallel context object' do
    first = saved_intent(tenant: 'one')[1]
    second = saved_intent(tenant: 'two')[1]
    entered = Queue.new
    release = Queue.new
    workers = [first, second].map do |message|
      Thread.new do
        Legion::Settings.with_overlay(data: { connected: true }) do
          Legion::TenantContext.with(message[:tenant_id]) do
            Legion::Context.with_task_context(message) do
              entered << Legion::Context.current_task_context[:entry_binding][:scope_ref]
              release.pop
            end
            Legion::Context.current_task_context
          end
        end
      end
    end
    expect(Timeout.timeout(3) { 2.times.map { entered.pop }.sort }).to eq(%w[app-one app-two])
    2.times { release << true }
    expect(workers.map(&:value)).to eq([nil, nil])
  ensure
    2.times { release << true } if release
    workers&.each { |worker| worker.join(3) }
  end
end
