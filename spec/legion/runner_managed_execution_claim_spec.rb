# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'
require 'legion/extensions/helpers/task'

RSpec.describe Legion::Runner, 'managed execution claims' do
  let(:database) { Sequel.sqlite }
  let(:binding) do
    { chain_id: @chain.id, chain_name: @chain[:name], root_function_id: @function.id,
      scope_kind: 'application', scope_ref: 'managed-claim', tenant_id: 'tenant', graph_revision: 'a' * 64 }
  end
  let(:options) do
    { task_id: @task.id, function_id: @function.id, runner_class: ManagedClaimRunner.name, function: 'perform',
      args: { value: 1 }, tenant_id: 'tenant', chain_id: @chain.id }
  end

  around do |example|
    Legion::Settings.with_overlay(data:      { connected: true, adapter: 'sqlite', creds: { database: 'managed-claim' } },
                                  transport: Legion::Service::Settings.transport) { example.run }
  ensure
    database.disconnect
  end

  before do
    database.create_table(:tasks) do
      primary_key :id
      String :status
      String :payload, text: true
      String :function_args, text: true
      String :results, text: true
      Integer :function_id
      String :tenant_id
      Integer :parent_id
      Integer :master_id
      Integer :relationship_id
      DateTime :cancelled_at
      String :execution_token
      String :attempt_id
    end
    database.create_table(:functions) do
      primary_key :id
      Integer :runner_id
      String :name
    end
    database.create_table(:runners) do
      primary_key :id
      String :namespace
    end
    database.create_table(:chains) do
      primary_key :id
      String :name
    end

    stub_const('Legion::Data::Model::Task', Class.new(Sequel::Model(database)) { set_dataset :tasks })
    stub_const('Legion::Data::Model::Function', Class.new(Sequel::Model(database)) { set_dataset :functions })
    stub_const('Legion::Data::Model::Runner', Class.new(Sequel::Model(database)) { set_dataset :runners })
    stub_const('Legion::Data::Model::Chain', Class.new(Sequel::Model(database)) { set_dataset :chains })
    stub_const('ManagedClaimRunner', Module.new do
      def self.perform(**)
        { success: true, context: Legion::Context.current_task_context }
      end
    end)

    @chain = Legion::Data::Model::Chain.create(name: 'managed-claim')
    runner = Legion::Data::Model::Runner.create(namespace: ManagedClaimRunner.name)
    @function = Legion::Data::Model::Function.create(runner_id: runner.id, name: 'perform')
    @task = Legion::Data::Model::Task.create(status: 'task.queued', function_id: @function.id, tenant_id: 'tenant',
                                             function_args: Legion::JSON.dump({ value: 1 }))
    @task.update(payload: Legion::JSON.dump({ message_type: 'dynamic', options: options, entry_binding: binding }))

    updater = Module.new
    updater.define_singleton_method(:claim_execution) { |**| raise 'claim stub not configured' }
    runners = Module.new
    runners.const_set(:Updater, updater)
    tasker = Module.new
    tasker.const_set(:Runners, runners)
    stub_const('Legion::Extensions::Tasker', tasker)
    @updater = updater
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Audit).to receive(:record)
  end

  def deliver(args: { value: 1 }, entry_binding: nil, **)
    fields = { runner_class: ManagedClaimRunner, function: :perform, task_id: @task.id, function_id: @function.id,
               tenant_id: 'tenant', chain_id: @chain.id, args: args, check_subtask: false }.merge(**)
    fields[:entry_binding] = entry_binding if entry_binding
    described_class.run(**fields)
  end

  def claimed_payload(attempt_id: 'attempt-1', execution_token: 'token-1')
    Legion::JSON.load(@task.refresh[:payload]).merge(execution: { attempt_id: attempt_id, execution_token: execution_token })
  end

  it 'recovers the persisted binding from a native child envelope before claiming and invoking the runner' do
    claim = { success: true, claimed: true, may_execute: true, task_id: @task.id, status: 'task.running',
              attempt_id: 'attempt-1', execution_token: 'token-1' }
    expect(@updater).to receive(:claim_execution) do |task_id:, function_id:, args:, context:, **|
      expect(task_id).to eq(@task.id)
      expect(function_id).to eq(@function.id)
      expect(args).to eq(value: 1)
      expect(context).to include(tenant_id: 'tenant', chain_id: @chain.id, entry_binding: binding)
      @task.update(status: 'task.running', payload: Legion::JSON.dump(claimed_payload))
      claim
    end
    events = []
    allow(Legion::Events).to receive(:emit) { |name, **event| events << [name, event] }

    response = deliver

    expect(response).to include(success: true, status: 'task.completed')
    expect(response.dig(:result, :context)).to include(attempt_id: 'attempt-1', execution_token: 'token-1')
    expect(@task.refresh[:status]).to eq('task.completed')
    payload = Legion::JSON.load(@task[:payload])
    expect(payload[:execution]).to eq(claim.slice(:attempt_id, :execution_token))
    scope = Digest::SHA256.hexdigest(Legion::JSON.dump(%w[sqlite managed-claim tenant]))
    receipt = payload.fetch(:outcome_event)
    expect(receipt).to eq(
      event_id: Digest::SHA256.hexdigest(Legion::JSON.dump([scope, @task.id, 'attempt-1', 'task.completed'])),
      task_reference: { task_id: @task.id, attempt_id: 'attempt-1', scope_sha256: scope }, status: 'task.completed'
    )
    expect(Legion::Runner::Status.persisted_outcome_receipt(task: @task, status: 'task.completed')).to eq(receipt)
    expect(events).to have_attributes(size: 1)
    expect(events.first.first).to eq('task.completed')
    expect(events.first.last).to include(receipt.except(:status), status: 'task.completed')

    expect(deliver).to include(success: false, status: 'task.skipped')
    expect(events).to have_attributes(size: 1)
  end

  it 'holds a duplicate claim response without invoking or completing the runner' do
    allow(@updater).to receive(:claim_execution).and_return(success: true, claimed: false, may_execute: false, task_id: @task.id,
                                                            status: 'task.running', attempt_id: 'attempt-1', execution_token: 'token-1')
    expect(ManagedClaimRunner).not_to receive(:perform)

    response = deliver

    expect(response).to include(success: false, status: 'task.blocked')
    expect(response.dig(:result, :reason)).to eq(:execution_claim_unavailable)
    expect(@task.refresh[:status]).to eq('task.queued')
  end

  it 'runs a verified local bound source without a remote claim and publishes its normal check' do
    owner = { principal_id: 'process:managed-owner', principal_type: :human, principal_source: :process, operation_owner: :process }
    local_context = {
      task_id:       @task.id,
      function_id:   @function.id,
      function:      'perform',
      runner_class:  ManagedClaimRunner.name,
      tenant_id:     'tenant',
      chain_id:      @chain.id,
      entry_binding: binding
    }.merge(owner)
    allow(Legion::Runner::Status).to receive(:local_bound_source_context).with(task_id: @task.id, args: { value: 1 }).and_return(local_context)
    allow(Legion::Runner::Status).to receive(:update).and_return({})
    expect(@updater).not_to receive(:claim_execution)
    check = double('check_subtask', publish: nil)
    expect(Legion::Transport::Messages::CheckSubtask).to receive(:new).with(
      hash_including(task_id: @task.id, function_id: @function.id, chain_id: @chain.id, entry_binding: binding)
    ).and_return(check)

    response = described_class.run(
      runner_class:     ManagedClaimRunner,
      function:         :perform,
      task_id:          @task.id,
      function_id:      @function.id,
      tenant_id:        'tenant',
      chain_id:         @chain.id,
      entry_binding:    binding,
      **owner,
      local_bound_task: true,
      args:             { value: 1 },
      check_subtask:    true,
      generate_task:    false
    )

    expect(response).to include(success: true, status: 'task.completed', task_id: @task.id)
  end

  it 'rejects a forged final argument before asking Tasker to claim the task' do
    expect(@updater).not_to receive(:claim_execution)
    expect(ManagedClaimRunner).not_to receive(:perform)

    response = deliver(args: { value: 2 })

    expect(response).to include(success: false, status: 'task.blocked')
    expect(@task.refresh[:status]).to eq('task.queued')
  end

  it 'rejects a supplied binding that differs from the persisted native task' do
    expect(@updater).not_to receive(:claim_execution)
    expect(ManagedClaimRunner).not_to receive(:perform)

    response = deliver(entry_binding: binding.merge(graph_revision: 'b' * 64))

    expect(response).to include(success: false, status: 'task.blocked')
    expect(@task.refresh[:status]).to eq('task.queued')
  end

  it 'requires and preserves the committed claim for direct status and helper updates' do
    payload = claimed_payload
    @task.update(status: 'task.running', payload: Legion::JSON.dump(payload))

    rejected = Legion::Runner::Status.update(task_id: @task.id, status: 'task.completed', token: 'foreign', attempt_id: 'attempt-1',
                                             tenant_id: 'tenant', function_id: @function.id)
    expect(rejected).to eq(changed: false, status: 'task.skipped')
    expect(@task.refresh[:status]).to eq('task.running')

    helper = Object.new.extend(Legion::Extensions::Helpers::Task)
    Legion::Context.with_task_context(task_id: @task.id, tenant_id: 'tenant', function_id: @function.id,
                                      attempt_id: 'attempt-1', execution_token: 'token-1') do
      expect(helper.task_update(@task.id, 'task.completed')).to be_truthy
    end

    expect(@task.refresh[:status]).to eq('task.completed')
    expect(Legion::JSON.load(@task[:payload])[:execution]).to eq(payload[:execution])
  end
end
