# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'

module RunnerOutcomeSpec
  module Runner
    extend Legion::Extensions::Definitions

    definition :diagnosed_failure, outcome_code: { path: %i[gate_result reason], values: %w[generation_failed validation_failed] }

    def self.diagnosed_failure(code:, private_result: false, **)
      { success: false, gate_result: { reason: code }, gaia_private: private_result, error: 'private diagnostic body' }
    end

    def self.success(**_args)
      { value: 'ok' }
    end

    def self.explicit_failure(**_args)
      { success: false, status: 'task.failed', result: nil }
    end

    def self.deferred(status:, **)
      { success: false, status: status }
    end

    def self.raises(**_args)
      raise ArgumentError, 'runner body failed'
    end

    def self.nil_result(**_args)
      nil
    end

    def self.scalar_result(**_args)
      'operation complete'
    end

    def self.array_result(**_args)
      %w[alice bob]
    end

    def self.blocked_result(**_args)
      { success: false, status: 'task.blocked', error: { code: 'blocked', message: 'not allowed' } }
    end

    def self.timeout_result(**_args)
      { success: false, status: 'timeout', error: { code: 504, message: 'deadline exceeded' } }
    end

    def self.numeric_failure(**_args)
      { success: false, status: 503, error: { code: 503, message: 'backend unavailable' } }
    end
  end
end

RSpec.describe Legion::Runner do
  before do
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Runner::Status).to receive(:update)
    allow(Legion::Transport::Messages::CheckSubtask).to receive_message_chain(:new, :publish)
  end

  it 'returns a completed outcome for a successful runner' do
    result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :success, generate_task: false, check_subtask: false)

    expect(result).to include(success: true, status: 'task.completed', result: { value: 'ok' })
    expect(Legion::Events).to have_received(:emit).with('task.completed', hash_including(status: 'task.completed'))
  end

  it 'returns and emits an explicit runner failure without fabricating success' do
    result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :explicit_failure, generate_task: false, check_subtask: false)

    expect(result).to include(success: false, status: 'task.failed')
    expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(status: 'task.failed'))
  end

  it 'carries only a declared result code to the local event and authoritative TaskUpdate' do
    code = +'validation_failed'
    result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :diagnosed_failure, task_id: 45,
                                 args: { code: code, outcome_code: 'injected' }, generate_task: false, check_subtask: false)
    expect(result.dig(:result, :error)).to eq('private diagnostic body')
    code.replace('credential_data')
    expect(Legion::Events).to have_received(:emit).with(
      'task.failed', task_id: 45, runner_class: RunnerOutcomeSpec::Runner.name, function: :diagnosed_failure,
                     status: 'task.failed', outcome_code: 'validation_failed'
    )
    expect(Legion::Runner::Status).to have_received(:update).with(
      task_id: 45, status: 'task.failed',
      runner_outcome: { runner_class: RunnerOutcomeSpec::Runner.name, function: 'diagnosed_failure',
                        gaia_private: false, outcome_code: 'validation_failed' }
    )
  end

  it 'withholds private or undeclared diagnostic values without losing the task failure' do
    [{ code: 'validation_failed', private_result: true }, { code: 'validation_failed', gaia_private: true },
     { code: 'credential_data' }, { code: { token: 'private' } }].each_with_index do |args, index|
      id = index + 50
      result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :diagnosed_failure,
                                   task_id: id, args: args, generate_task: false, check_subtask: false)
      expect(result).to include(success: false, status: 'task.failed')
      expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(task_id: id))
      expect(Legion::Events).not_to have_received(:emit).with('task.failed', hash_including(task_id: id, outcome_code: anything))
      expect(Legion::Runner::Status).not_to have_received(:update).with(
        hash_including(task_id: id, runner_outcome: hash_including(outcome_code: anything))
      )
    end
  end

  %w[task.skipped task.cancelled].each do |status|
    it "records #{status} once without starting a child or teaching a failure" do
      result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :deferred,
                                   task_id: 42, args: { status: status })

      expect(result).to include(success: false, task_id: 42, status: status)
      expect(Legion::Runner::Status).to have_received(:update).with(
        task_id: 42, status: status,
        runner_outcome: { runner_class: RunnerOutcomeSpec::Runner.name, function: 'deferred', gaia_private: false }
      ).once
      expect(Legion::Events).to have_received(:emit).with(status, hash_including(task_id: 42, status: status)).once
      expect(Legion::Events).not_to have_received(:emit).with('task.failed', anything)
      expect(Legion::Events).not_to have_received(:emit).with('task.completed', anything)
      expect(Legion::Transport::Messages::CheckSubtask).not_to have_received(:new)
    end
  end

  it 'carries just the restriction marker across both successful and failed private work' do
    { success: 'task.completed', explicit_failure: 'task.failed' }.each do |operation, status|
      described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: operation, task_id: 43,
                          args: { metadata: { access_scope: 'team' }, content: 'sensitive' }, generate_task: false, check_subtask: false)
      expect(Legion::Events).to have_received(:emit).with(
        status, task_id: 43, runner_class: RunnerOutcomeSpec::Runner.name, function: operation, status: status, gaia_private: true
      )
    end
  end

  it 'preserves a caught exception as a failed result and failed event' do
    result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :raises,
                                 generate_task: false, check_subtask: false, catch_exceptions: true)

    expect(result[:success]).to be false
    expect(result[:status]).to eq('task.exception')
    expect(result[:result][:error]).to include(message: 'runner body failed', backtrace: an_instance_of(Array))
    expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(status: 'task.exception'))
  end

  it 'preserves the original exception when exception catching is disabled' do
    raised = nil
    expect do
      described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :raises, generate_task: false, check_subtask: false)
    end.to raise_error(ArgumentError) { |error| raised = error }

    expect(raised).to be_a(ArgumentError)
    expect(raised.message).to eq('runner body failed')
    expect(raised.backtrace).to include(a_string_matching(/runner_outcome_spec\.rb/))
    expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(status: 'task.exception'))
  end

  %i[nil_result scalar_result array_result].each do |function|
    it "accepts #{function} as the raw completed result" do
      expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)

      result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: function,
                                   generate_task: false, check_subtask: false, catch_exceptions: true)

      expected = { nil_result: nil, scalar_result: 'operation complete', array_result: %w[alice bob] }.fetch(function)
      expect(result).to include(success: true, status: 'task.completed', result: expected)
      expect(Legion::Events).to have_received(:emit).with('task.completed', hash_including(status: 'task.completed'))
    end
  end

  # [canonical status, raw status preserved in the result body, success]
  {
    blocked_result:  ['task.blocked', 'task.blocked', false],
    timeout_result:  ['task.expired', 'timeout', false],
    numeric_failure: ['task.failed', 503, false]
  }.each do |function, expected|
    it "preserves the explicit #{function} outcome" do
      result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: function,
                                   generate_task: false, check_subtask: false)

      expect(result).to include(success: expected[2], status: expected[0])
      expect(result[:result][:status]).to eq(expected[1])
      expect(result[:result]).to include(error: hash_including(:message))
      expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(status: expected[0]))
    end
  end
end
