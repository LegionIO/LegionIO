# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'

module RunnerOutcomeSpec
  module Runner
    def self.success(**_args)
      { value: 'ok' }
    end

    def self.explicit_failure(**_args)
      { success: false, status: 'task.failed', result: nil }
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

  it 'preserves a caught exception as a failed result and failed event' do
    result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :raises,
                                 generate_task: false, check_subtask: false, catch_exceptions: true)

    expect(result[:success]).to be false
    expect(result[:status]).to eq('task.exception')
    expect(result[:result][:error]).to include(message: 'runner body failed', backtrace: an_instance_of(Array))
    expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(status: 'task.exception'))
  end

  it 'preserves the original exception when exception catching is disabled' do
    expect do
      described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: :raises, generate_task: false, check_subtask: false)
    end.to raise_error(ArgumentError, 'runner body failed')

    expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(status: 'task.exception'))
  end

  %i[nil_result scalar_result].each do |function|
    it "rejects #{function} without recording success or triggering downstream tasks" do
      expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)

      result = described_class.run(runner_class: RunnerOutcomeSpec::Runner, function: function,
                                   generate_task: false, catch_exceptions: true)

      expect(result).to include(success: false, status: 'task.exception')
      expect(result[:result][:error]).to include(class: 'TypeError', message: include('must return a Hash'))
      expect(Legion::Events).to have_received(:emit).with('task.failed', hash_including(status: 'task.exception'))
      expect(Legion::Events).not_to have_received(:emit).with('task.completed', anything)
    end
  end
end
