# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'
require 'legion/audit'
require 'legion/extensions/helpers/task'

RSpec.describe Legion::Runner, 'relationship result handoff' do
  let(:database) { Sequel.sqlite }
  let(:helper) { Object.new.extend(Legion::Extensions::Helpers::Task) }
  let(:runner) do
    stub_const('TestRunners::Continuation', Module.new do
      def self.record(**)
        { success: true, lineage: Legion::Context.current_task_context }
      end

      def self.owner_only(**)
        { success: true, metadata: { access_scope: 'private' }, text: 'owner detail' }
      end
    end)
  end
  let(:task_id) { Legion::Data::Model::Task.insert(status: 'task.running') }
  let(:lineage) { { task_id: task_id, parent_id: 7, master_id: 3, relationship_id: 4, function_id: 5 } }

  around do |example|
    Legion::Settings.with_overlay(data: { connected: true }, transport: Legion::Service::Settings.transport) { example.run }
  ensure
    database.disconnect
  end

  before do
    database.create_table(:tasks) do
      primary_key :id
      String :status
      String :results, text: true
      String :payload, text: true
      String :function_args, text: true
      DateTime :cancelled_at
      String :tenant_id
      String :execution_token
      Integer :attempt_id
      Integer :function_id
      Integer :parent_id
      Integer :master_id
      Integer :relationship_id
    end
    stub_const('Legion::Data::Model::Task', Class.new(Sequel::Model(database)) { set_dataset :tasks })
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Audit).to receive(:record)
  end

  def run_child(function: :record, args: {}, **)
    described_class.run(runner_class: runner, function: function, args: args, check_subtask: false, **lineage)
  end

  it 'retains child identity and its public result across the next task read' do
    result = run_child(args: { parent_id: 99, arbitrary: 'business value' })

    expect(result[:success]).to be(true)
    context = result.dig(:result, :lineage)
    expect(context).to eq(lineage.merge(function: :record, runner_class: runner.name))
    row = Legion::Data::Model::Task[task_id]
    expect(row[:status]).to eq('task.completed')
    expect(Legion::JSON.load(row[:results])).to include(lineage: hash_including(**lineage))
  end

  it 'keeps a status-only update from erasing a prior result' do
    run_child
    prior = Legion::Data::Model::Task[task_id][:results]
    Legion::Runner::Status.update(task_id: task_id)
    expect(Legion::Data::Model::Task[task_id][:results]).to eq(prior)
  end

  it 'preserves attribution independently of requested permissions and restores the enclosing task' do
    tags = { principal_id: 'origin', principal_type: 'worker', originating_principal_id: 'initiator', originating_principal_type: 'service',
             correlation_id: 'job-correlation', tenant_id: 'workspace', worker_id: 'worker' }
    Legion::Context.with_task_context({ task_id: 99 }) do
      response = described_class.run(runner_class: runner, function: :record, **tags, roles: ['admin'], generate_task: false, check_subtask: false)
      expect(response.dig(:result, :lineage)).to eq(tags.merge(function: :record, runner_class: runner.name))
      expect(Legion::Context.current_task_context).to eq(task_id: 99)
    end
  end

  it 'leaves unrelated invocations status-only' do
    described_class.run(runner_class: runner, function: :record, task_id: task_id, check_subtask: false)
    expect(Legion::Data::Model::Task[task_id].values).to include(status: 'task.completed', results: nil)
  end

  context 'when a tracked function declares a public disposition' do
    before do
      runner.extend(Legion::Extensions::Definitions)
      runner.definition(:advance, outputs: { success: { type: :boolean, persist: true }, status: { type: :symbol, persist: true },
                                             context: { type: :hash } })
      runner.define_singleton_method(:advance) do |status: :ready, **|
        { success: status != :failed, status: status, context: { operation_id: 'local' } }
      end
    end

    def advance(args: {}, **)
      described_class.run(runner_class: runner.name, function: 'advance', task_id: task_id, args: args, check_subtask: false, **)
    end

    it 'writes the declared result in the status update while preserving the full caller result' do
      result = advance(outputs: { context: { persist: true } })
      expect(result.dig(:result, :context, :operation_id)).to eq('local')
      task = Legion::Data::Model::Task[task_id]
      expect(task[:status]).to eq('task.completed')
      expect(Legion::JSON.load(task[:results])).to eq(success: true, status: 'ready')
    end

    it 'keeps each stage separate and does not retain undeclared fields on a child' do
      advance(args: { status: :planned }, relationship_id: 12)
      expect(Legion::JSON.load(Legion::Data::Model::Task[task_id][:results])).to eq(success: true, status: 'planned')
    end

    it 'keeps the generated parent in the execution tenant and ignores a business argument of the same name' do
      database.create_table(:runners) do
        primary_key :id
        String :namespace
      end
      database.create_table(:functions) do
        primary_key :id
        Integer :runner_id
        String :name
      end
      stub_const('Legion::Data::Model::Runner', Class.new(Sequel::Model(database)) { set_dataset :runners })
      stub_const('Legion::Data::Model::Function', Class.new(Sequel::Model(database)) { set_dataset :functions })
      runner_id = Legion::Data::Model::Runner.insert(namespace: runner.name)
      function_id = Legion::Data::Model::Function.insert(runner_id: runner_id, name: 'advance')
      response = described_class.run(runner_class: runner, function: :advance, tenant_id: 'workspace',
                                     args: { tenant_id: 'business' }, check_subtask: false)
      task = Legion::Data::Model::Task[response.fetch(:task_id)]
      expect(task.values).to include(status: 'task.completed', tenant_id: 'workspace', function_id: function_id)
      expect(Legion::JSON.load(task[:results])).to eq(success: true, status: 'ready')
    end

    it 'does not save the selected fields for restricted inputs or failed work' do
      advance(args: { metadata: { access_scope: 'private' } })
      expect(Legion::Data::Model::Task[task_id][:results]).to be_nil
      Legion::Data::Model::Task[task_id].update(status: 'task.running')
      expect(advance(args: { status: :failed })).to include(status: 'task.failed')
      expect(Legion::Data::Model::Task[task_id][:results]).to be_nil
    end

    it 'passes the same minimal result to the database owner' do
      id = task_id
      expect(Legion::Transport::Messages::TaskUpdate).to receive(:new).with(
        task_id: id, status: 'task.completed', results: { success: true, status: :ready },
        runner_outcome: { runner_class: runner.name, function: 'advance', gaia_private: false }
      ).and_return(double(publish!: { accepted: true, status: :accepted }))
      Legion::Settings.with_overlay(data: { connected: false }) { advance }
    end
  end

  it 'keeps owner-scoped input and output out of shared task results' do
    run_child(args: { metadata: { access_scope: 'private' } })
    expect(Legion::Data::Model::Task[task_id][:results]).to be_nil
    Legion::Data::Model::Task[task_id].update(status: 'task.running')
    expect(run_child(function: :owner_only)).to include(success: true)
    expect(Legion::Data::Model::Task[task_id].values).to include(status: 'task.completed', results: nil)
  end

  it 'stores a skipped condition through the positional helper without a second execution' do
    result = { success: true, valid: false, status: 'task.skipped' }
    expect(helper.task_update(task_id, result[:status], results: result)).to be(true)
    task = Legion::Data::Model::Task[task_id]
    expect(task[:status]).to eq('task.skipped')
    expect(Legion::JSON.load(task[:results])).to eq(result)
  end

  it 'preserves the result for the updater on a worker without direct database access' do
    id = task_id
    expect(Legion::Data::Model::Task).not_to receive(:[])
    expect(Legion::Transport::Messages::TaskUpdate).to receive(:new).with(
      task_id: id, status: 'task.completed', results: hash_including(lineage: hash_including(**lineage)),
      runner_outcome: { runner_class: runner.name, function: 'record', gaia_private: false }
    ).and_return(double(publish!: { accepted: true, status: :accepted }))

    Legion::Settings.with_overlay(data: { connected: false }) { run_child }
    expect(Legion::Events).not_to have_received(:emit)
    expect(Legion::Audit).to have_received(:record).with(hash_including(status: 'forwarded')).once
  end

  it 'returns a failed publication to the calling stage' do
    rejection = { accepted: false, status: :unroutable }
    expect(Legion::Transport::Messages::TaskUpdate).to receive(:new).with(
      task_id: task_id, status: 'task.skipped', results: { valid: false }
    ).and_return(double(publish: rejection))
    expect(helper.task_update(task_id, 'task.skipped', results: { valid: false }, use_database: false)).to eq(rejection)
  end

  it 'keeps the same public helper fields on database and transport writes' do
    fields = { payload: { job: 'weekly' }, function_args: { limit: 5 } }
    expect(helper.task_update(task_id, 'task.queued', **fields)).to be(true)
    row = Legion::Data::Model::Task[task_id]
    fields.each { |key, expected| expect(Legion::JSON.load(row[key])).to eq(expected) }
  end

  it 'does not replace existing results with a nil or serialized owner record' do
    row = Legion::Data::Model::Task[task_id]
    row.update(results: 'previous')
    [nil, Legion::JSON.dump({ access_scope: 'private' })].each do |result|
      helper.task_update(task_id, 'task.queued', results: result)
      expect(row.refresh[:results]).to eq('previous')
    end
  end

  it 'records running only for the scheduled execution that owns the task' do
    scope = { tenant_id: 'blue', attempt_id: 2, execution_token: 'current' }
    row = Legion::Data::Model::Task[task_id]
    row.update(scope.merge(status: 'task.queued'))

    [{ attempt_id: 1 }, { tenant_id: 'red' }, { execution_token: 'old' }].each do |mismatch|
      expect(helper.task_update(task_id, 'task.running', **scope, **mismatch)).to eq(changed: false, status: 'task.skipped')
      expect(row.refresh[:status]).to eq('task.queued')
    end
    expect(helper.task_update(task_id, 'task.running', **scope)).to be(true)
    expect(row.refresh.values).to include(scope.merge(status: 'task.running'))
  end

  it 'retains the runner execution scope when a worker forwards a progress update' do
    expect(Legion::Transport::Messages::TaskUpdate).to receive(:new).with(
      task_id: task_id, status: 'task.running', tenant_id: 'blue', attempt_id: 2, token: 'current'
    ).and_return(double(publish: :accepted))
    result = helper.task_update(task_id, 'task.running', use_database: false, tenant_id: 'blue', attempt_id: 2, execution_token: 'current')
    expect(result).to eq(:accepted)
  end

  describe 'when delivery races another writer' do
    let(:row) { Legion::Data::Model::Task[task_id] }
    let(:checks) { Legion::Transport::Messages::CheckSubtask }

    before { allow(checks).to receive(:new).and_return(double(publish: nil)) }

    def deliver(args: {}, **)
      described_class.run(runner_class: runner, function: :record, args: args, **lineage, **)
    end

    def expect_no_outcome
      expect(Legion::Events).not_to have_received(:emit)
      expect(checks).not_to have_received(:new)
      expect(Legion::Audit).not_to have_received(:record)
    end

    %w[task.cancelled task.skipped task.failed task.completed failed completed].each do |status|
      it "avoids re-executing #{status}" do
        row.update(status: status, results: 'prior')
        expect(runner).not_to receive(:record)
        expect(deliver).to include(success: false, result: nil)
        expect(row.refresh.values).to include(status: status, results: 'prior')
        expect_no_outcome
      end
    end

    it 'keeps the winner when the job was cancelled while the runner was busy' do
      allow(runner).to receive(:record) do
        row.update(status: 'task.cancelled', results: 'prior')
        { success: true }
      end
      expect(deliver).to include(status: 'task.cancelled', success: false, result: nil)
      expect(row.refresh.values).to include(status: 'task.cancelled', results: 'prior')
      expect_no_outcome
    end

    it 'keeps attempts scoped without treating an intermediate status as an outcome' do
      row.update(tenant_id: 'team', attempt_id: 3)
      expect(runner).to receive(:record).once.and_return({ status: 'task.queued' })
      expect(deliver(tenant_id: 'other', attempt_id: 3)[:status]).to eq('task.skipped')
      expect(deliver(tenant_id: 'team', attempt_id: 2)[:status]).to eq('task.skipped')
      expect(deliver(tenant_id: 'team', attempt_id: 3)[:status]).to eq('task.queued')
      expect(row.refresh.status).to eq('task.queued')
      expect_no_outcome
    end

    it 'ignores a retry response when the operation succeeded' do
      reply = described_class.run(runner_class: runner, function: :record, **lineage) { :retried }
      expect(reply).to include(success: true, status: 'task.completed')
      expect(row.refresh.status).to eq('task.completed')
      expect(checks).to have_received(:new).once
    end

    [true, false].each do |same_chain|
      it "requests confirmation for a stored continuation only when its chain matches (#{same_chain})" do
        database.create_table(:relationships) do
          primary_key :id
          Integer :trigger_id
          Integer :chain_id
          TrueClass :active
          TrueClass :allow_new_chains
        end
        model = stub_const('Legion::Data::Model::Relationship', Class.new(Sequel::Model(database)) { set_dataset :relationships })
        row.update(function_id: 5)
        model.create(trigger_id: 5, chain_id: 9, active: true, allow_new_chains: false)
        model.create(trigger_id: 5, active: false, allow_new_chains: true)
        outbound = double('dependent check')
        expect(checks).to receive(:new).with(hash_excluding(:publisher_confirm, :mandatory, :spool)).and_return(outbound)
        expect(outbound).to receive(same_chain ? :publish! : :publish).once
        deliver(chain_id: same_chain ? 9 : 11, mandatory: false, publisher_confirm: false, spool: true)
      end
    end

    it 'rejects a cancellation timestamp set between the final read and the write' do
      model = Legion::Data::Model::Task
      allow(model).to receive(:where).and_wrap_original do |original, *fields|
        row.update(cancelled_at: Time.now) if fields.first.is_a?(Hash) && fields.first.key?(:cancelled_at)
        original.call(*fields)
      end
      expect(deliver).to include(status: 'task.cancelled', success: false)
      expect(row.refresh[:cancelled_at]).not_to be_nil
      expect_no_outcome
    end

    it 'publishes the committed result and original arguments once, even if the caller reuses both objects' do
      args = { choice: { key: 'initial' } }
      checks_sent = []
      allow(checks).to receive(:new) do |**fields|
        checks_sent << fields
        double(publish: nil)
      end
      database.transaction do
        reply = deliver(args: args)
        args[:choice][:key] = 'changed'
        reply[:result][:success] = false
        expect_no_outcome
      end
      expect(checks_sent.size).to eq(1)
      expect(checks_sent.first.dig(:original_args, :choice, :key)).to eq('initial')
      expect(checks_sent.first[:result]).to eq(Legion::JSON.load(row.refresh[:results]))
      expect(Legion::Events).to have_received(:emit).with('task.completed', hash_including(task_id: task_id)).once
      expect(Legion::Audit).to have_received(:record).once
    end

    [true, false].each do |nested|
      it "publishes nothing after a #{nested ? 'savepoint' : 'transaction'} rollback" do
        expect(row.status).to eq('task.running')
        attempt = lambda do
          deliver
          raise Sequel::Rollback
        end
        database.transaction do
          nested ? database.transaction(savepoint: true) { attempt.call } : attempt.call
        end
        expect(row.refresh.status).to eq('task.running')
        expect_no_outcome
      end
    end

    it 'checks the final status when the same transaction supersedes an outcome' do
      database.transaction do
        deliver
        row.update(status: 'task.cancelled')
      end
      expect_no_outcome
    end

    it 'does not publish superseded relationship output within the same commit' do
      database.transaction do
        deliver
        row.update(results: Legion::JSON.dump({ revised: true }))
      end
      expect_no_outcome
    end

    it 'keeps the original task attribution for a deferred event and audit' do
      function = +'record'
      account = +'tenant'
      database.transaction do
        described_class.run(runner_class: runner, function: function, tenant_id: account, check_subtask: false, **lineage)
        function.replace('reused')
        account.replace('another')
      end
      expect(Legion::Events).to have_received(:emit).with('task.completed', hash_including(function: 'record', tenant_id: 'tenant'))
      expect(Legion::Audit).to have_received(:record).with(hash_including(resource: "#{runner.name}/record"))
    end

    it 'keeps the error observed at execution even if the caller amends the returned message' do
      allow(runner).to receive(:record).and_raise(IOError.new(+'unavailable'))
      database.transaction do
        result = deliver(catch_exceptions: true)
        result.dig(:result, :error, :message).replace('amended')
        expect_no_outcome
      end
      expect(Legion::Audit).to have_received(:record).with(hash_including(status: 'failure', detail: hash_including(error: 'unavailable')))
    end

    it 'lets Tasker validate a remote result before learning or branching' do
      job = runner
      id = task_id
      expect(Legion::Data::Model::Task).not_to receive(:[])
      published = { accepted: true, status: :accepted }
      expect(Legion::Transport::Messages::TaskUpdate).to receive(:new).with(
        task_id: id, status: 'task.completed', token: 'active', tenant_id: 'tenant',
        runner_outcome: { runner_class: job.name, function: 'record', attempt_id: 8, gaia_private: true }
      ).ordered.and_return(double(publish!: published))
      expect(checks).to receive(:new).with(
        hash_including(task_id: id, execution_token: 'active', attempt_id: 8, gaia_private: true, required_parent_status: 'task.completed')
      ).ordered.and_return(double(publish!: published))
      Legion::Settings.with_overlay(data: { connected: false }) do
        deliver(execution_token: 'active', tenant_id: 'tenant', attempt_id: 8, args: { access_scope: 'private' })
      end
      expect(Legion::Events).not_to have_received(:emit)
    end

    it 'does not treat a business token as the execution id' do
      deliver(token: 'application data')
      expect(checks).to have_received(:new).with(hash_excluding(:execution_token))
    end

    it 'stops after configured rejected publications without posting a dependent check' do
      id = task_id
      update = double('TaskUpdate')
      expect(Legion::Transport::Messages::TaskUpdate).to receive(:new).with(hash_including(task_id: id)).and_return(update)
      expect(update).to receive(:publish!).twice.and_raise(Legion::Transport::PublishRejected.new(result: { accepted: false, status: :unroutable }))
      Legion::Settings.with_overlay(data: { connected: false }, transport: { task_update_attempts: 2 }) do
        expect { deliver }.to raise_error(Legion::Transport::PublishRejected)
      end
      expect_no_outcome
    end
  end
end
