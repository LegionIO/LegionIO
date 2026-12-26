# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'

RSpec.describe Legion::Runner, 'conditional skips' do
  let(:database) { Sequel.sqlite }
  let(:runner) do
    stub_const('TestRunners::ScheduledPoll', Module.new do
      extend Legion::Extensions::Definitions

      definition :collect, conditional_skip: :queued
      definition :legacy

      def self.collect(**)
        { success: true, status: 'task.skipped', reason: :superseded, skip_if_queued: true }
      end

      def self.legacy(**)
        { success: true, status: 'task.skipped', reason: :superseded, skip_if_queued: true }
      end
    end)
  end
  let(:task) { Legion::Data::Model::Task.create(status: 'task.queued', function_id: 3, tenant_id: 'example') }

  around do |example|
    Legion::Settings.with_overlay(data: { connected: true }, transport: Legion::Service::Settings.transport) { example.run }
  ensure
    database.disconnect
  end

  before do
    database.create_table(:tasks) do
      primary_key :id
      String :status
      Integer :function_id
      String :tenant_id
      DateTime :cancelled_at
      Integer :attempt_id
      String :execution_token
    end
    stub_const('Legion::Data::Model::Task', Class.new(Sequel::Model(database)) { set_dataset :tasks })
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Audit).to receive(:record)
    expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)
    expect(Legion::Transport::Messages::TaskUpdate).not_to receive(:new)
  end

  def deliver(function: :collect, task_id: task.id, tenant_id: 'example', **, &)
    described_class.run(runner_class: runner.name, function: function, task_id: task_id, tenant_id: tenant_id, args: {}, **, &)
  end

  def expect_no_outcome
    expect(Legion::Events).not_to have_received(:emit)
    expect(Legion::Audit).not_to have_received(:record)
  end

  it 'reports the original queued skip once and leaves a repeated delivery alone' do
    expect(deliver).to include(status: 'task.skipped')
    expect(deliver).to include(status: 'task.skipped', result: nil)
    expect(task.refresh.status).to eq('task.skipped')
    expect(Legion::Events).to have_received(:emit).with('task.skipped', hash_including(task_id: task.id)).once
    expect(Legion::Audit).to have_received(:record).once
  end

  it 'preserves a worker that starts between the returned decision and finalization' do
    reply = deliver { task.update(status: 'task.running') }
    expect(reply).to include(success: false, status: 'task.running', result: nil)
    expect(task.refresh.status).to eq('task.running')
    expect_no_outcome
  end

  it 'still compares the observed state in the final write' do
    row = task
    allow(Legion::Data::Model::Task).to receive(:where).and_wrap_original do |query, *fields|
      row.update(status: 'task.running') if fields.first.is_a?(Hash) && fields.first[:status] == 'task.queued'
      query.call(*fields)
    end
    expect(deliver).to include(success: false, result: nil)
    expect(task.refresh.status).to eq('task.running')
    expect_no_outcome
  end

  it 'does not infer a condition from incoming options or a result from a function without the declaration' do
    expect(deliver(function: :legacy, conditional_skip: :queued, skip_if_queued: true) { task.update(status: 'task.running') })
      .to include(status: 'task.skipped')
    expect(task.refresh.status).to eq('task.skipped')
    expect(Legion::Events).to have_received(:emit).with('task.skipped', anything).once
  end

  it 'allows a worker that actually ran the poll to finish with no changes' do
    allow(runner).to receive(:collect) do
      task.update(status: 'task.running')
      { success: true, status: 'task.skipped', reason: :no_changes }
    end
    expect(deliver(skip_if_queued: true)).to include(status: 'task.skipped')
    expect(task.refresh.status).to eq('task.skipped')
    expect(Legion::Events).to have_received(:emit).with('task.skipped', anything).once
  end

  it 'retains a cancellation or prior terminal state' do
    expect(deliver { task.update(cancelled_at: Time.now) }).to include(status: 'task.cancelled', result: nil)
    expect(task.refresh.status).to eq('task.queued')
    task.update(cancelled_at: nil)
    expect(deliver { task.update(status: 'task.completed') }).to include(status: 'task.skipped', result: nil)
    expect(task.refresh.status).to eq('task.completed')
    expect_no_outcome
  end

  it 'keeps the exact tenant and execution scope' do
    expect(deliver(tenant_id: nil)).to include(result: nil)
    expect(task.refresh.status).to eq('task.queued')
    expect(deliver { task.update(attempt_id: 5) }).to include(result: nil)
    expect(task.refresh.status).to eq('task.queued')
    expect_no_outcome
  end

  it 'does not forward a guarded skip when local ownership cannot be verified' do
    expect(deliver(task_id: 999)).to include(result: nil)
    Legion::Settings.with_overlay(data: { connected: false }) do
      expect(deliver(task_id: 999)).to include(result: nil)
    end
    expect_no_outcome
  end
end
