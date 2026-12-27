# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'
require 'amq/protocol'

module TestRunners
  module CheckSubtaskTest
    def self.do_work(**_args)
      { result: 'done' }
    end

    def self.record_status(status:, **)
      { requested_status: status }
    end
  end
end

RSpec.describe 'Runner.run CheckSubtask forwarding' do
  before do
    stub_const('Legion::Exception::HandledTask', Class.new(StandardError)) unless defined?(Legion::Exception::HandledTask)
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Runner::Status).to receive(:generate_task_id).and_return({ task_id: 42 })
    allow(Legion::Runner::Status).to receive(:update)
  end

  %w[completed failed task.cancelled].each do |business_status|
    it "keeps the function argument #{business_status} out of task creation and control fields" do
      target = TestRunners::CheckSubtaskTest
      expect(Legion::Runner::Status).to receive(:generate_task_id).with(hash_excluding(:status)).and_return({ task_id: 52 })
      expect(Legion::Transport::Messages::CheckSubtask).to receive(:new) do |**fields|
        expect(fields).not_to have_key(:status)
        expect(fields).to include(required_parent_status: 'task.completed', task_id: 52)
        expect(fields[:original_args]).to include(status: business_status)
        double(publish: nil)
      end
      result = Legion::Runner.run(runner_class: target, function: :record_status, status: business_status)
      expect(result).to include(success: true, status: 'task.completed', result: { requested_status: business_status })
      expect(Legion::Events).to have_received(:emit).with('task.completed', hash_including(task_id: 52)).once
    end
  end

  it 'publishes the runner name in a broker-encodable header for an untracked subscription' do
    business_args = { limit: 1, action: :sample }
    expect(Legion::Transport::Messages::CheckSubtask).to receive(:new).once.and_wrap_original do |constructor, **fields|
      message = constructor.call(**fields)
      expect(fields).not_to have_key(:exchange)
      expect(fields).to include(runner_class: TestRunners::CheckSubtaskTest.name, task_id: nil, function: 'do_work',
                                result: { result: 'done' }, original_args: { limit: 1, action: :sample })
      expect(message.headers[:function]).to eq('do_work')
      expect(AMQ::Protocol::Table.encode(message.headers)).not_to be_empty
      expect(message).to receive(:publish).once
      message
    end

    Legion::Runner.run(runner_class: TestRunners::CheckSubtaskTest, function: :do_work,
                       exchange: 'lex.source', result: { previous: true }, original_args: { limit: 99 },
                       args: business_args, generate_task: false, check_subtask: true)
    expect(business_args).to eq(limit: 1, action: :sample)
  end

  # When args: is provided explicitly, args != opts (no aliasing), so task_id/master_id
  # must be forwarded explicitly to CheckSubtask.new — they won't appear via **opts.
  describe 'explicit args: path — task_id and master_id must be forwarded' do
    let(:check_subtask_dbl) { double('check_subtask', publish: nil) }

    before do
      allow(Legion::Transport::Messages::CheckSubtask).to receive(:new).and_return(check_subtask_dbl)
    end

    it 'forwards task_id explicitly when args: is provided' do
      Legion::Runner.run(
        runner_class:  TestRunners::CheckSubtaskTest,
        function:      :do_work,
        task_id:       99,
        args:          { some_param: 'value' },
        check_subtask: true
      )
      expect(Legion::Transport::Messages::CheckSubtask).to have_received(:new).with(
        hash_including(task_id: 99)
      )
    end

    it 'forwards master_id explicitly when args: is provided' do
      Legion::Runner.run(
        runner_class:  TestRunners::CheckSubtaskTest,
        function:      :do_work,
        task_id:       99,
        master_id:     7,
        args:          { some_param: 'value' },
        check_subtask: true
      )
      expect(Legion::Transport::Messages::CheckSubtask).to have_received(:new).with(
        hash_including(master_id: 7)
      )
    end

    it 'forwards both task_id and master_id when args: is provided' do
      Legion::Runner.run(
        runner_class:  TestRunners::CheckSubtaskTest,
        function:      :do_work,
        task_id:       55,
        master_id:     3,
        args:          { payload: 'data' },
        check_subtask: true
      )
      expect(Legion::Transport::Messages::CheckSubtask).to have_received(:new).with(
        hash_including(task_id: 55, master_id: 3)
      )
    end
  end
end
