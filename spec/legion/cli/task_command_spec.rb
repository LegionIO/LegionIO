# frozen_string_literal: true

require 'spec_helper'
require 'thor'
require 'sequel'
require 'legion/cli/output'
require 'legion/cli/connection'
require 'legion/cli/error'
require 'legion/cli/task_command'
require 'legion/cli/trigger'
require 'legion/transport/messages/dynamic'

RSpec.describe Legion::CLI::Task do
  let(:out) { instance_double(Legion::CLI::Output::Formatter, success: nil, error: nil, warn: nil, spacer: nil, header: nil, detail: nil, table: nil, json: nil, status: 'ok') }

  before do
    allow_any_instance_of(described_class).to receive(:formatter).and_return(out)
  end

  def stub_data_connection
    allow(Legion::CLI::Connection).to receive(:config_dir=)
    allow(Legion::CLI::Connection).to receive(:log_level=)
    allow(Legion::CLI::Connection).to receive(:ensure_data)
    allow(Legion::CLI::Connection).to receive(:shutdown)
  end

  def stub_transport_connection
    allow(Legion::CLI::Connection).to receive(:ensure_transport)
  end

  describe 'task submission' do
    let(:db) { Sequel.sqlite }
    let(:message) { instance_double(Legion::Transport::Messages::Dynamic, publish: { accepted: true, status: :accepted }) }

    before do
      stub_data_connection
      stub_transport_connection
      allow(Legion::Service).to receive(:new)
      allow(Legion::Transport::Messages::Dynamic).to receive(:new).and_return(message)

      db.create_table(:extensions) do
        primary_key :id
        String :name
        String :exchange
        TrueClass :active, default: true
      end
      db.create_table(:runners) do
        primary_key :id
        Integer :extension_id
        String :name
        String :namespace
        String :routing_key
        String :queue
        TrueClass :active, default: true
      end
      db.create_table(:functions) do
        primary_key :id
        Integer :runner_id
        String :name
        String :args
        TrueClass :active, default: true
        TrueClass :remote_invocable, default: true
      end
      db.create_table(:tasks) do
        primary_key :id
        Integer :function_id
        String :function_args
        String :status
        Integer :task_delay
      end
      base = Sequel::Model(db)
      stub_const('Legion::Data::Model::Extension', Class.new(base) { set_dataset :extensions })
      stub_const('Legion::Data::Model::Runner', Class.new(base) { set_dataset :runners })
      stub_const('Legion::Data::Model::Function', Class.new(base) { set_dataset :functions })
      stub_const('Legion::Data::Model::Task', Class.new(base) { set_dataset :tasks })
      Legion::Data::Model::Extension.insert(id: 1, name: 'demo', exchange: 'lex.demo')
      Legion::Data::Model::Runner.insert(id: 7, extension_id: 1, name: 'jobs', namespace: 'Demo::Jobs',
                                         routing_key: 'lex.demo.runners.jobs', queue: 'jobs')
      Legion::Data::Model::Function.insert(id: 11, runner_id: 7, name: 'dispatch', args: Legion::JSON.dump({ message: 'keyreq' }))
    end

    after { db.disconnect }

    it 'runs the Thor alias with the registered routing prefix and task identity' do
      described_class.start(%w[run demo.jobs.dispatch message:now --json])

      expect(Legion::Transport::Messages::Dynamic).to have_received(:new).with(
        hash_including(task_id: 1, function_id: 11, function: 'dispatch', args: { message: 'now' },
                       routing_key: 'lex.demo.runners.jobs.dispatch', runner_class: 'Demo::Jobs')
      )
      expect(message).to have_received(:publish).once
      expect(out).to have_received(:json).with({ task_id: 1, status: 'queued', routing_key: 'lex.demo.runners.jobs.dispatch' })
    end

    it 'keeps JSON mode when Thor parses the option on the parent command' do
      require 'legion/cli'

      Legion::CLI::Main.start(%w[task run demo.jobs.dispatch message:now --json])

      expect(out).to have_received(:json).with(hash_including(status: 'queued', task_id: 1))
      expect(out).not_to have_received(:success)
    end

    it 'stores a delayed option-selected task without publishing or losing its first argument' do
      described_class.start(%w[trigger message:later --extension demo --runner jobs --function dispatch --delay 30 --json])

      expect(Legion::Data::Model::Task.first.values).to include(status: 'task.delayed', function_id: 11, task_delay: 30,
                                                                function_args: Legion::JSON.dump({ message: 'later' }))
      expect(Legion::CLI::Connection).not_to have_received(:ensure_transport)
      expect(Legion::Transport::Messages::Dynamic).not_to have_received(:new)
      expect(out).to have_received(:json).with({ task_id: 1, status: 'delayed', delay: 30 })
    end

    it 'reports a rejected publication and marks the queued task failed' do
      allow(message).to receive(:publish).and_return({ accepted: false, status: :unroutable })

      expect { described_class.start(%w[run demo.jobs.dispatch message:now]) }.to raise_error(SystemExit)
      expect(out).to have_received(:error).with(/publication was rejected/)
      expect(out).not_to have_received(:success)
      expect(Legion::Data::Model::Task.first[:status]).to eq('task.failed')
    end

    it 'refuses local-only targets before inserting immediate or delayed tasks' do
      Legion::Data::Model::Function[11].update(remote_invocable: false)

      [0, 30].each do |delay|
        expect { described_class.start(%W[run demo.jobs.dispatch message:now --delay #{delay}]) }.to raise_error(SystemExit)
      end
      expect(Legion::Data::Model::Task.count).to eq(0)
      expect(Legion::Transport::Messages::Dynamic).not_to have_received(:new)
    end

    it 'keeps the legacy queue command, exchange and queue fallback, and nil publish success' do
      Legion::Data::Model::Runner[7].update(routing_key: nil)
      allow(message).to receive(:publish).and_return(nil)

      expect do
        Legion::Cli::Trigger.start(%w[queue message:a:b --extension demo --runner jobs --function dispatch])
      end.to output(/Task: 1 was queued/).to_stdout
      expect(Legion::Transport::Messages::Dynamic).to have_received(:new).with(
        hash_including(task_id: 1, function_id: 11, args: { message: 'a:b' }, routing_key: 'lex.demo.jobs.dispatch')
      )
      expect(message).to have_received(:publish).once
    end

    it 'preserves the legacy delay and queues only the requested function' do
      expect do
        Legion::Cli::Trigger.start(%w[queue message:later --extension demo --runner jobs --function dispatch --delay 2])
      end.to output(/will be run in 2s/).to_stdout
      expect(Legion::Data::Model::Task.first.values).to include(status: 'task.delayed', task_delay: 2, function_id: 11)
      expect(Legion::Transport::Messages::Dynamic).not_to have_received(:new)
    end

    it 'does not substitute the only available function when the legacy target is unknown' do
      expect do
        expect { Legion::Cli::Trigger.start(%w[queue --extension demo --runner jobs --function unknown]) }.to raise_error(SystemExit)
      end.to output(/Function not found/).to_stderr
      expect(Legion::Data::Model::Task.count).to eq(0)
    end
  end

  describe 'list' do
    before { stub_data_connection }

    it 'queries tasks and renders table' do
      task_model = double('Legion::Data::Model::Task')
      stub_const('Legion::Data::Model::Task', task_model)

      fake_dataset = double('dataset')
      allow(task_model).to receive(:order).and_return(fake_dataset)
      allow(fake_dataset).to receive(:limit).and_return(fake_dataset)
      allow(fake_dataset).to receive(:map).and_return([])

      expect(out).to receive(:table).with(%w[id function status created relationship], [])
      described_class.start(%w[list])
    end

    it 'applies status filter when provided' do
      task_model = double('Legion::Data::Model::Task')
      stub_const('Legion::Data::Model::Task', task_model)

      fake_dataset = double('dataset')
      allow(task_model).to receive(:order).and_return(fake_dataset)
      allow(fake_dataset).to receive(:limit).and_return(fake_dataset)
      allow(fake_dataset).to receive(:where).and_return(fake_dataset)
      allow(fake_dataset).to receive(:map).and_return([])

      expect(fake_dataset).to receive(:where)
      described_class.start(%w[list -s completed])
    end
  end

  describe 'show' do
    before { stub_data_connection }

    it 'displays task details' do
      task_model = double('Legion::Data::Model::Task')
      stub_const('Legion::Data::Model::Task', task_model)

      fake_task = double('task', values: {
                           id: 42, status: 'completed', function_id: 1, relationship_id: nil,
        runner_id: 2, created: Time.now, updated: Time.now,
        parent_id: nil, master_id: nil, args: nil
                         })
      allow(task_model).to receive(:[]).with(42).and_return(fake_task)

      expect(out).to receive(:header).with('Task #42')
      expect(out).to receive(:detail)
      described_class.start(%w[show 42])
    end

    it 'reports error for missing task' do
      task_model = double('Legion::Data::Model::Task')
      stub_const('Legion::Data::Model::Task', task_model)
      allow(task_model).to receive(:[]).with(999).and_return(nil)

      expect(out).to receive(:error).with('Task 999 not found')
      expect { described_class.start(%w[show 999]) }.to raise_error(SystemExit)
    end

    it 'outputs JSON when --json flag is set' do
      task_model = double('Legion::Data::Model::Task')
      stub_const('Legion::Data::Model::Task', task_model)

      fake_task = double('task', values: { id: 1, status: 'queued' })
      allow(task_model).to receive(:[]).with(1).and_return(fake_task)

      expect(out).to receive(:json).with(hash_including(id: 1))
      described_class.start(%w[show 1 --json])
    end
  end

  describe 'logs' do
    before { stub_data_connection }

    it 'displays log entries' do
      log_model = class_double('Legion::Data::Model::TaskLog')
      stub_const('Legion::Data::Model::TaskLog', log_model)

      fake_dataset = double('dataset')
      allow(log_model).to receive(:where).and_return(fake_dataset)
      allow(fake_dataset).to receive(:order).and_return(fake_dataset)
      allow(fake_dataset).to receive(:limit).and_return(fake_dataset)
      allow(fake_dataset).to receive(:map).and_return([%w[1 - 2026-01-01 started]])

      expect(out).to receive(:table).with(%w[id node created entry], [%w[1 - 2026-01-01 started]])
      described_class.start(%w[logs 10])
    end

    it 'warns when no logs found' do
      log_model = class_double('Legion::Data::Model::TaskLog')
      stub_const('Legion::Data::Model::TaskLog', log_model)

      fake_dataset = double('dataset')
      allow(log_model).to receive(:where).and_return(fake_dataset)
      allow(fake_dataset).to receive(:order).and_return(fake_dataset)
      allow(fake_dataset).to receive(:limit).and_return(fake_dataset)
      allow(fake_dataset).to receive(:map).and_return([])

      expect(out).to receive(:warn).with(/No logs found/)
      described_class.start(%w[logs 10])
    end
  end

  describe 'purge' do
    before { stub_data_connection }

    it 'reports no tasks to purge when count is zero' do
      task_model = double('Legion::Data::Model::Task')
      stub_const('Legion::Data::Model::Task', task_model)

      fake_dataset = double('dataset')
      allow(task_model).to receive(:where).and_return(fake_dataset)
      allow(fake_dataset).to receive(:count).and_return(0)

      expect(out).to receive(:success).with('No tasks to purge')
      described_class.start(%w[purge])
    end

    it 'deletes old tasks when confirmed' do
      task_model = double('Legion::Data::Model::Task')
      stub_const('Legion::Data::Model::Task', task_model)

      fake_dataset = double('dataset')
      allow(task_model).to receive(:where).and_return(fake_dataset)
      allow(fake_dataset).to receive(:count).and_return(5)
      allow(fake_dataset).to receive(:delete)

      expect(out).to receive(:success).with('Purged 5 tasks')
      described_class.start(%w[purge -y])
    end
  end

  describe 'helper methods' do
    let(:instance) { described_class.new }

    describe '#short_status' do
      it 'removes task. prefix' do
        expect(instance.send(:short_status, 'task.completed')).to eq('completed')
      end

      it 'returns non-string values unchanged' do
        expect(instance.send(:short_status, nil)).to be_nil
      end
    end

    describe '#format_time' do
      it 'formats Time objects' do
        t = Time.new(2026, 3, 15, 10, 30, 0)
        expect(instance.send(:format_time, t)).to eq('2026-03-15 10:30:00')
      end

      it 'returns dash for nil' do
        expect(instance.send(:format_time, nil)).to eq('-')
      end
    end
  end
end
