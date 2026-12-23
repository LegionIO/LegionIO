# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner'

module MetricsSpecRunner
  def self.success(**)
    { value: 'ok' }
  end

  def self.failure(**)
    { success: false, status: 'task.failed' }
  end
end
require 'legion/metrics'

module MetricsSpecSupport
  class Metric
    attr_reader :samples

    def initialize
      @samples = Hash.new(0)
    end

    def increment(labels: {}, by: 1)
      @samples[labels] += by
    end

    def set(value, labels: {})
      @samples[labels] = value
    end
  end

  class Registry
    def initialize
      @metrics = {}
    end

    def counter(name, **)
      @metrics[name] ||= Metric.new
    end

    def gauge(name, **)
      @metrics[name] ||= Metric.new
    end

    def sample(name, labels: {})
      @metrics.fetch(name).samples.fetch(labels)
    end
  end
end

RSpec.describe Legion::Metrics do
  before(:each) { described_class.reset! }
  after(:each) { described_class.reset! }

  describe '.available?' do
    it 'returns false when prometheus-client is absent' do
      hide_const('Prometheus::Client') if defined?(Prometheus::Client)
      expect(described_class.available?).to be false
    end

    it 'returns true when prometheus-client is loaded' do
      stub_const('Prometheus::Client', Module.new)
      expect(described_class.available?).to be true
    end
  end

  describe '.setup' do
    it 'is a no-op when prometheus-client is absent' do
      hide_const('Prometheus::Client') if defined?(Prometheus::Client)
      expect { described_class.setup }.not_to raise_error
    end
  end

  context 'with prometheus-client stubbed' do
    let(:fake_counter) { instance_double('Counter', increment: nil) }
    let(:fake_gauge) { instance_double('Gauge', set: nil) }
    let(:fake_registry) do
      reg = instance_double('Registry')
      allow(reg).to receive(:counter).and_return(fake_counter)
      allow(reg).to receive(:gauge).and_return(fake_gauge)
      reg
    end

    before do
      stub_const('Prometheus::Client', Module.new)
      stub_const('Prometheus::Client::Registry', Class.new)
      allow(Prometheus::Client::Registry).to receive(:new).and_return(fake_registry)
      described_class.setup
    end

    it 'creates a registry' do
      expect(described_class.registry).to eq(fake_registry)
    end

    it 'increments tasks_total on ingress.received' do
      expect(fake_counter).to receive(:increment).with(labels: { status: 'queued' })
      Legion::Events.emit('ingress.received')
    end

    it 'increments tasks_total on an actual Runner success' do
      expect(fake_counter).to receive(:increment).with(labels: { status: 'success' })
      Legion::Runner.run(runner_class: MetricsSpecRunner, function: :success, generate_task: false, check_subtask: false)
    end

    it 'increments tasks_total on an actual Runner failure' do
      expect(fake_counter).to receive(:increment).with(labels: { status: 'failure' })
      Legion::Runner.run(runner_class: MetricsSpecRunner, function: :failure, generate_task: false, check_subtask: false)
    end
    it 'does not duplicate listeners when setup is repeated' do
      expect(fake_counter).to receive(:increment).with(labels: { status: 'success' }).once
      described_class.setup
      Legion::Runner.run(runner_class: MetricsSpecRunner, function: :success, generate_task: false, check_subtask: false)
    end

    it 'increments consent_violations on governance event' do
      expect(fake_counter).to receive(:increment).with(no_args)
      Legion::Events.emit('governance.consent_violation')
    end
  end

  context 'with a registry that records exported samples' do
    let(:sample_registry) { MetricsSpecSupport::Registry.new }

    around do |example|
      Legion::Settings.with_overlay(telemetry: { safety: { enabled: true } }) { example.run }
    end

    before do
      Legion::Telemetry::SafetyMetrics.instance_variable_set(:@escalation_count, 0)
      Legion::Telemetry::SafetyMetrics.instance_variable_set(:@governance_count, 0)
      Legion::Telemetry::SafetyMetrics.instance_variable_set(:@probe_count, 0)
      stub_const('Prometheus::Client', Module.new)
      stub_const('Prometheus::Client::Registry', Class.new)
      allow(Prometheus::Client::Registry).to receive(:new).and_return(sample_registry)
      described_class.setup
      Legion::Telemetry::SafetyMetrics.start
    end

    it 'exports actual runner outcomes and safety ratios through the shared registry' do
      Legion::Runner.run(runner_class: MetricsSpecRunner, function: :success, generate_task: false, check_subtask: false)
      Legion::Runner.run(runner_class: MetricsSpecRunner, function: :failure, generate_task: false, check_subtask: false)
      Legion::Events.emit('governance.consent_violation')
      described_class.refresh_gauges

      expect(sample_registry.sample(:legion_tasks_total, labels: { status: 'success' })).to eq(1)
      expect(sample_registry.sample(:legion_tasks_total, labels: { status: 'failure' })).to eq(1)
      expect(sample_registry.sample(:legion_error_rate)).to eq(0.5)
      expect(sample_registry.sample(:legion_safety_tool_failure_ratio,
                                    labels: { agent_id: 'unknown' })).to eq(0.5)
      expect(sample_registry.sample(:legion_safety_governance_override_total)).to eq(1)
    end

    %i[expiry restart].each do |reset|
      it "clears previously exported safety gauges after #{reset}" do
        now = Time.now
        allow(Time).to receive(:now).and_return(now)
        Legion::Events.emit('ingress.received', agent_id: 'expiring-worker')
        Legion::Events.emit('task.failed', agent_id: 'expiring-worker')
        Legion::Events.emit('synapse.confidence_update', agent_id: 'expiring-worker', delta: -0.25)
        described_class.refresh_gauges
        labels = { agent_id: 'expiring-worker' }
        expect(sample_registry.sample(:legion_safety_actions_per_minute, labels: labels)).to eq(1)
        expect(sample_registry.sample(:legion_safety_tool_failure_ratio, labels: labels)).to eq(1.0)
        expect(sample_registry.sample(:legion_safety_confidence_drift, labels: labels)).to eq(-0.25)

        if reset == :expiry
          allow(Time).to receive(:now).and_return(now + 301)
        else
          Legion::Telemetry::SafetyMetrics.start
        end
        described_class.refresh_gauges

        expect(sample_registry.sample(:legion_safety_actions_per_minute, labels: labels)).to eq(0)
        expect(sample_registry.sample(:legion_safety_tool_failure_ratio, labels: labels)).to eq(0.0)
        expect(sample_registry.sample(:legion_safety_confidence_drift, labels: labels)).to eq(0.0)
      end
    end
    it 'retains concurrent safety counter updates without lost increments' do
      threads = 10.times.map do
        Thread.new { 100.times { Legion::Events.emit('governance.consent_violation') } }
      end
      threads.each(&:join)
      described_class.refresh_gauges

      expect(sample_registry.sample(:legion_safety_governance_override_total)).to eq(1000)
    end

    it 'retains safety totals when setup replaces the Prometheus registry' do
      Legion::Events.emit('governance.consent_violation')
      described_class.refresh_gauges
      replacement_registry = MetricsSpecSupport::Registry.new
      allow(Prometheus::Client::Registry).to receive(:new).and_return(replacement_registry)

      described_class.reset!
      described_class.setup
      Legion::Telemetry::SafetyMetrics.start
      described_class.refresh_gauges

      expect(replacement_registry.sample(:legion_safety_governance_override_total)).to eq(1)
    end
  end
end
