# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'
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
    Legion::Settings.with_overlay(data: { connected: true }) { example.run }
  ensure
    database.disconnect
  end

  before do
    database.create_table(:tasks) do
      primary_key :id
      String :status
      String :results, text: true
    end
    stub_const('Legion::Data::Model::Task', Class.new(Sequel::Model(database)) { set_dataset :tasks })
    allow(Legion::Events).to receive(:emit)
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

  it 'keeps owner-scoped input and output out of shared task results' do
    run_child(args: { metadata: { access_scope: 'private' } })
    expect(Legion::Data::Model::Task[task_id][:results]).to be_nil
    run_child(function: :owner_only)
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
      task_id: id, status: 'task.completed', results: hash_including(lineage: hash_including(**lineage))
    ).and_return(double(publish: nil))

    Legion::Settings.with_overlay(data: { connected: false }) { run_child }
  end

  it 'returns a failed publication to the calling stage' do
    rejection = { accepted: false, status: :unroutable }
    expect(Legion::Transport::Messages::TaskUpdate).to receive(:new).with(
      task_id: task_id, status: 'task.skipped', results: { valid: false }
    ).and_return(double(publish: rejection))
    expect(helper.task_update(task_id, 'task.skipped', results: { valid: false }, use_database: false)).to eq(rejection)
  end
end
