# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/actors/every'
require 'legion/extensions/actors/poll'

RSpec.describe Legion::Extensions, 'timer shutdown' do
  let(:instances) { Concurrent::Array.new }
  let(:entered) { Queue.new }
  let(:release) { Queue.new }
  let(:done) { Queue.new }

  around do |example|
    keys = %i[@loaded_extensions @running_instances @subscription_pool]
    old = keys.to_h { |key| [key, described_class.instance_variable_get(key)] }
    described_class.instance_variable_set(:@loaded_extensions, [])
    described_class.instance_variable_set(:@running_instances, instances)
    described_class.instance_variable_set(:@subscription_pool, nil)
    Legion::Settings.with_overlay(extensions: { shutdown_timeout: 2 }) { example.run }
  ensure
    release << true
    instances.each(&:cancel)
    old.each { |key, value| described_class.instance_variable_set(key, value) }
  end

  def busy_actor(base:, **)
    start = entered
    resume = release
    finish = done
    operation = base == Legion::Extensions::Actors::Every ? :runner : :poll_cycle
    actor = Class.new(base) do
      def time = 60
      def run_now? = true

      define_method(operation) do
        start << true
        resume.pop(timeout: 5)
        finish << true
      end
    end.new
    instances << actor
    expect(entered.pop(timeout: 2)).to be(true)
    actor
  end

  [Legion::Extensions::Actors::Every, Legion::Extensions::Actors::Poll].each do |base|
    it "does not schedule an untracked disabled #{base.name} callback" do
      expect(Concurrent::TimerTask).not_to receive(:new)
      actor = Class.new(base) do
        def enabled? = false
        def run_now? = true
      end.new
      actor.cancel
      expect(actor.timer_drained?).to be(true)
    end

    it "waits for an admitted #{base.name} callback even when the scheduler has stopped" do
      actor = busy_actor(base: base)
      cancelled = Queue.new
      allow(actor).to receive(:cancel).and_wrap_original do |method|
        method.call
        cancelled << true
      end
      shutdown = Thread.new do
        Legion::Settings.with_overlay(extensions: { shutdown_timeout: 2 }) { described_class.shutdown }
      end
      expect(cancelled.pop(timeout: 1)).to be(true)
      expect(shutdown.join(0.05)).to be_nil
      expect(instances).to include(actor)
      release << true
      expect(shutdown.join(2)).not_to be_nil
      expect(done.pop(timeout: 1)).to be(true)
      expect(instances).to be_empty
    ensure
      release << true
      shutdown&.join(3)
    end
  end

  it 'cancels timers before the subscription pool consumes the shared timeout' do
    actor = busy_actor(base: Legion::Extensions::Actors::Every)
    pool = double('subscription pool', shutdown: true)
    described_class.instance_variable_set(:@subscription_pool, pool)
    expect(pool).to receive(:wait_for_termination) do |seconds|
      expect(seconds).to be_between(0, 2)
      release << true
      expect(actor.wait_for_timer(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 1)).to be(true)
      true
    end
    described_class.shutdown
    expect(instances).to be_empty
  end

  it 'retains an overdue timer for a second drain attempt' do
    actor = busy_actor(base: Legion::Extensions::Actors::Every)
    result = Legion::Settings.with_overlay(extensions: { shutdown_timeout: 0.05 }) { described_class.shutdown }
    expect(result).to eq(:quiescing)
    expect(instances).to include(actor)
    release << true
    expect(done.pop(timeout: 1)).to be(true)
    described_class.shutdown
    expect(instances).to be_empty
  end

  it 'does not start delayed timers or admit queued ticks after cancellation' do
    delayed = nil
    callback = nil
    timer = instance_double(Concurrent::TimerTask, shutdown: true)
    task = instance_double(Concurrent::ScheduledTask, cancel: true)
    allow(Concurrent::TimerTask).to receive(:new) do |**_, &block|
      callback = block
      timer
    end
    allow(Concurrent::ScheduledTask).to receive(:execute) do |_, &block|
      delayed = block
      task
    end
    actor = Class.new(Legion::Extensions::Actors::Every) { def delay = 10 }.new
    expect(actor).not_to receive(:runner)
    expect(timer).not_to receive(:execute)
    actor.cancel
    delayed.call
    callback.call
    expect(actor.timer_drained?).to be(true)
  end
end
