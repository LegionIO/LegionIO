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
    keys = %i[@loaded_extensions @running_instances @subscription_pool @extensions @packaged_extension_paths]
    old = keys.to_h { |key| [key, described_class.instance_variable_get(key)] }
    described_class.instance_variable_set(:@loaded_extensions, [])
    described_class.instance_variable_set(:@running_instances, instances)
    described_class.instance_variable_set(:@subscription_pool, nil)
    config = Legion::Settings::Loader.new[:extensions].merge(shutdown_timeout: 2)
    Legion::Settings.with_overlay(extensions: config) { example.run }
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

  it 'accepts local work on a fresh dispatcher following shutdown' do
    Legion::Dispatch.reset!
    Legion::Dispatch.submit { done << :before }
    expect(done.pop(timeout: 2)).to eq(:before)
    described_class.shutdown
    Legion::Dispatch.submit { done << :after }
    expect(done.pop(timeout: 2)).to eq(:after)
  ensure
    Legion::Dispatch.reset!
  end

  it 'applies new package and agentic filters on the next discovery after drain' do
    described_class.instance_variable_set(:@extensions, nil)
    allow(described_class).to receive(:gem_names_for_discovery)
      .and_return([{ name: 'lex-agentic-memory' }], [{ name: 'lex-agentic-memory' }, { name: 'lex-tick' }])
    expect(described_class.find_extensions.map { |entry| entry[:gem_name] }).to eq(['lex-agentic-memory'])
    described_class.shutdown
    Legion::Settings.with_overlay(extensions: { agentic: { allowed: [] } }) do
      expect(described_class.find_extensions.map { |entry| entry[:gem_name] }).to eq(['lex-tick'])
    end
  end

  it 'keeps the same dispatcher and discovery snapshot until running and queued jobs finish' do
    Legion::Dispatch.reset!
    dispatcher = Legion::Dispatch::Local.new(pool_size: 1)
    Legion::Dispatch.instance_variable_set(:@dispatcher, dispatcher)
    snapshot = [{ gem_name: 'lex-tick' }]
    described_class.instance_variable_set(:@extensions, snapshot)
    Legion::Dispatch.submit do
      entered << true
      release.pop(timeout: 5)
      done << :running
    end
    expect(entered.pop(timeout: 2)).to be(true)
    Legion::Dispatch.submit { done << :queued }
    2.times do
      result = Legion::Settings.with_overlay(extensions: { shutdown_timeout: 0.05 }) { described_class.shutdown }
      expect(result).to eq(:quiescing)
      expect(described_class.find_extensions).to be(snapshot)
      expect(Legion::Dispatch.dispatcher).to be(dispatcher)
    end
    release << true
    described_class.shutdown
    expect(2.times.map { done.pop(timeout: 2) }).to eq(%i[running queued])
    expect(described_class.instance_variable_get(:@extensions)).to be_nil
    expect(Legion::Dispatch.dispatcher).not_to be(dispatcher)
  ensure
    release << true
    Legion::Dispatch.reset!
  end

  it 'retains a subscription worker after a timeout instead of forcing it to stop' do
    pool = double('subscription pool', shutdown: true)
    described_class.instance_variable_set(:@subscription_pool, pool)
    allow(pool).to receive(:wait_for_termination).and_return(false, true)
    expect(pool).not_to receive(:kill)
    expect(described_class.shutdown).to eq(:quiescing)
    expect(described_class.instance_variable_get(:@subscription_pool)).to be(pool)
    described_class.shutdown
    expect(described_class.instance_variable_get(:@subscription_pool)).to be_nil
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

  it 'retires a duplicated owner only once when a later shutdown is retried' do
    first = Legion::Extensions::Actors::Every.allocate
    last = Legion::Extensions::Actors::Every.allocate
    calls = []
    first.define_singleton_method(:shutdown) { calls << :first }
    last.define_singleton_method(:shutdown) do
      calls << :last
      raise IOError, 'temporary close failure' if calls.count(:last) == 1
    end
    instances.push(first, first, last)

    expect { described_class.shutdown }.to raise_error(IOError, 'temporary close failure')
    expect(instances).to eq([last])
    described_class.shutdown
    expect(instances).to be_empty
    expect(calls).to eq(%i[first last last])
  end

  it 'retains an overdue timer for a second drain attempt' do
    actor = busy_actor(base: Legion::Extensions::Actors::Every)
    retired = []
    actor.define_singleton_method(:shutdown) { retired << timer_drained? }
    result = Legion::Settings.with_overlay(extensions: { shutdown_timeout: 0.05 }) { described_class.shutdown }
    expect(result).to eq(:quiescing)
    expect(retired).to be_empty
    expect(instances).to include(actor)
    release << true
    expect(done.pop(timeout: 1)).to be(true)
    described_class.shutdown
    expect(instances).to be_empty
    described_class.shutdown
    expect(retired).to eq([true])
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
