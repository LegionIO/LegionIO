# frozen_string_literal: true

require 'spec_helper'
require 'legion/chat/notification_queue'
require 'legion/chat/notification_bridge'
require 'legion/alerts'
require 'legion/runner'

RSpec.describe Legion::Chat::NotificationBridge do
  let(:queue) { Legion::Chat::NotificationQueue.new }
  let(:bridge) { described_class.new(queue: queue) }

  describe '#match_priority (via send)' do
    it 'matches alert patterns as critical' do
      priority = bridge.send(:match_priority, 'alert.fired')
      expect(priority).to eq(:critical)
    end

    it 'matches extinction wildcard as critical' do
      priority = bridge.send(:match_priority, 'extinction.mesh_isolation')
      expect(priority).to eq(:critical)
    end

    it 'returns nil for unmatched events' do
      priority = bridge.send(:match_priority, 'some.random.event')
      expect(priority).to be_nil
    end
  end

  describe '#format_notification' do
    it 'formats alert events' do
      msg = bridge.send(:format_notification, 'alert.fired', { rule: 'error_spike', severity: 'warning' })
      expect(msg).to include('[ALERT]')
      expect(msg).to include('error_spike')
    end

    it 'formats extinction events' do
      msg = bridge.send(:format_notification, 'extinction.mesh_isolation', {})
      expect(msg).to include('[EXTINCTION]')
    end

    it 'formats unknown events with event name' do
      msg = bridge.send(:format_notification, 'custom.event', {})
      expect(msg).to include('[custom.event]')
    end
  end

  describe '#pending_notifications' do
    it 'returns empty when no notifications' do
      expect(bridge.pending_notifications).to eq([])
    end
  end

  describe '#has_urgent?' do
    it 'delegates to queue' do
      expect(bridge.has_urgent?).to be false
    end
  end

  it 'delivers real task failures and the resulting default threshold alert' do
    events = Legion::Events.dup
    events.clear
    stub_const('Legion::Events', events)
    alerts = Legion::Alerts.dup
    alerts.reset!
    stub_const('Legion::Alerts', alerts)
    allow(Legion::Audit).to receive(:record)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:alerts).and_return(rules: nil)
    allow(Legion::Settings).to receive(:dig).and_call_original
    allow(Legion::Settings).to receive(:dig).with(:chat, :notifications, :patterns).and_return(nil)
    runner = Module.new do
      def self.fail_task(**)
        { success: false }
      end
    end
    stub_const('MonitoringFailureRunner', runner)
    fired = []
    Legion::Events.on('alert.fired') { |event| fired << event }
    Legion::Alerts.setup
    bridge.start
    rule = Legion::Alerts::DEFAULT_RULES.find { |entry| entry[:name] == 'error_spike' }

    rule[:condition][:count_threshold].times do
      Legion::Runner.run(runner_class: runner, function: :fail_task, generate_task: false, check_subtask: false)
    end
    Legion::Events.emit('worker.lifecycle', worker_id: 'worker-1', from_state: 'active', to_state: 'paused')

    notifications = bridge.pending_notifications
    expect(notifications).to include(
      hash_including(source: 'task.failed', message: include('MonitoringFailureRunner.fail_task')),
      hash_including(source: 'alert.fired', priority: :critical, message: include('error_spike')),
      hash_including(source: 'worker.lifecycle', message: include('worker-1', 'paused'))
    )
    expect(fired).to contain_exactly(
      hash_including(event: 'alert.fired', trigger_event: 'task.failed', rule: 'error_spike')
    )
  end
end
