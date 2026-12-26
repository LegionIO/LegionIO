# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/helpers/task'

RSpec.describe Legion::Extensions::Helpers::Task do
  subject(:helper) { Object.new.extend(described_class) }

  let(:task_model) { double('Legion::Data::Model::Task') }

  before { stub_const('Legion::Data::Model::Task', task_model) }

  describe '#generate_task_id' do
    it 'persists the CLI delay in seconds alongside the serialized function arguments' do
      args = { message: 'later' }
      row = { function_id: 11, status: 'task.delayed', function_args: Legion::JSON.dump(args), task_delay: 30 }
      expect(task_model).to receive(:insert).with(row).and_return(42)

      result = helper.generate_task_id(function_id: 11, status: 'task.delayed', runner_id: 7, args: args, delay: 30)

      expect(result).to eq(row.merge(success: true, task_id: 42))
    end

    it 'rounds fractional seconds up to the next whole second' do
      expect(task_model).to receive(:insert).with(hash_including(task_delay: 2)).and_return(42)

      helper.generate_task_id(function_id: 11, status: 'task.delayed', delay: 1.25)
    end

    it 'preserves an explicit zero without changing the default queued status' do
      expect(task_model).to receive(:insert).with({ function_id: 11, status: 'task.queued', task_delay: 0 }).and_return(42)

      helper.generate_task_id(function_id: 11, delay: 0)
    end

    it 'leaves the delay unset when omitted and preserves the existing payload' do
      payload = { source: 'example' }
      row = { function_id: 11, status: 'task.queued', payload: Legion::JSON.dump(payload), parent_id: 9 }
      expect(task_model).to receive(:insert).with(row).and_return(42)

      helper.generate_task_id(function_id: 11, payload: payload, parent_id: 9)
    end

    it 'rejects negative or nonfinite delays before inserting an undispatchable task' do
      expect(task_model).not_to receive(:insert)

      [-1, Float::INFINITY, Float::NAN].each do |delay|
        expect { helper.generate_task_id(function_id: 11, delay: delay) }.to raise_error(ArgumentError, /task delay/)
      end
    end
  end
end
