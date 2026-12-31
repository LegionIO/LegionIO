# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

RSpec.describe Legion::Runner, 'dormant managed entries' do
  around { |example| Legion::Settings.with_overlay(data: { connected: false }) { example.run } }

  it 'holds a declared root before creation, invocation, completion or child publication' do
    runner = stub_const('BoundRootFixture', Module.new do
      extend Legion::Extensions::Definitions

      definition :start, entry_binding: { required: true, chain_name: 'installed-chain', scope_kind: :application }
      def self.start(**) = raise('must not execute')
    end)
    expect(Legion::Runner::Status).not_to receive(:generate_task_id)
    expect(Legion::Runner::Status).not_to receive(:update)
    expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)
    expect(described_class.run(runner_class: runner, function: :start, args: {}))
      .to include(success: false, status: 'task.blocked', result: include(reason: :managed_admission_unavailable))
  end

  it 'does not autoload an ordinary stopped task or change malformed-name handling' do
    namespace = stub_const('StoppedAutoloadFixture', Module.new)
    Dir.mktmpdir('stopped-autoload-') do |directory|
      path = File.join(directory, 'ordinary.rb')
      File.write(path, "raise 'must not autoload a stopped job'\n")
      namespace.autoload(:Ordinary, path)
      allow(Legion::Runner::Status).to receive(:stopped_status).and_return('task.cancelled')
      expect(described_class.run(runner_class: 'StoppedAutoloadFixture::Ordinary', function: :work, task_id: 31, args: {}))
        .to include(status: 'task.cancelled')
      expect(namespace.autoload?(:Ordinary)).to eq(path)
      expect(described_class.declared_entry_binding(runner_class: 'invalid name()', function: :work)).to be_nil
    end
  end

  it 'retains ordinary autoload exception handling and the existing completion callback' do
    namespace = stub_const('FailingAutoloadFixture', Module.new)
    Dir.mktmpdir('failing-autoload-') do |directory|
      path = File.join(directory, 'ordinary.rb')
      File.write(path, "raise 'ordinary fixture load failure'\n")
      namespace.autoload(:Ordinary, path)
      callbacks = []
      result = described_class.run(runner_class: 'FailingAutoloadFixture::Ordinary', function: :work, args: {},
                                   generate_task: false, check_subtask: false, catch_exceptions: true) { |**fields| callbacks << fields }
      expect(result).to include(success: false, status: 'task.exception')
      expect(callbacks.size).to eq(1)
    end
  end
end
