# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/in_process'

RSpec.describe Legion::Extensions, 'callback shutdown' do
  let(:active) { Concurrent::Array.new }
  let(:entered) { Queue.new }
  let(:release) { Queue.new }
  let(:finished) { Queue.new }
  let(:host) { Legion::Service.allocate }

  around do |example|
    keys = %i[@loaded_extensions @running_instances @subscription_pool @extensions @packaged_extension_paths]
    old = keys.to_h { |key| [key, described_class.instance_variable_get(key)] }
    described_class.instance_variable_set(:@loaded_extensions, [])
    described_class.instance_variable_set(:@running_instances, active)
    described_class.instance_variable_set(:@subscription_pool, nil)
    Legion::Settings.with_overlay(extensions: { shutdown_timeout: 2 }) { example.run }
  ensure
    active.each(&:cancel)
    3.times { release << true }
    host.instance_variable_get(:@extension_drain)&.join(3)
    Legion::Dispatch.reset!
    old.each { |key, value| described_class.instance_variable_set(key, value) }
  end

  def hold_callback(**)
    entered << true
    release.pop(timeout: 8)
    finished << true
  end

  def quick_drain(**)
    Legion::Settings.with_overlay(extensions: { shutdown_timeout: 0.1 }) { host.drain_extensions }
  end

  [Legion::Extensions::Actors::Once, Legion::Extensions::Actors::Loop].each do |base|
    it "retains an entered #{base.name} operation across a deadline, then releases it on retry" do
      callback = method(:hold_callback)
      action = base == Legion::Extensions::Actors::Once ? :runner : :action
      actor = Class.new(base) do
        def delay = 0.01

        define_method(action) { callback.call }
      end.new
      active << actor
      expect(entered.pop(timeout: 3)).to be(true)
      expect(quick_drain).to be(false)
      expect(active).to include(actor)
      expect(finished).to be_empty
      release << true
      expect(host.drain_extensions).to be(true)
      expect(finished.pop(timeout: 2)).to be(true)
      expect(entered).to be_empty
      expect(active).to be_empty
    end
  end

  it 'blocks every queued Once task after cancellation' do
    callbacks = []
    task = double('scheduled job', cancel: true)
    allow(Concurrent::ScheduledTask).to receive(:execute) do |_, &work|
      callbacks << work
      task
    end
    actor = Class.new(Legion::Extensions::Actors::Once) do
      def functions = %i[first second]
    end.new
    active << actor
    expect(actor).not_to receive(:runner)
    expect(host.drain_extensions).to be(true)
    callbacks.each(&:call)
    expect(task).to have_received(:cancel).twice
  end

  it 'lets a callback request shutdown without waiting on itself' do
    begin_stop = Queue.new
    result = Queue.new
    service = host
    actor = Class.new(Legion::Extensions::Actors::Once) do
      def delay = 0.01

      define_method(:runner) do
        begin_stop.pop(timeout: 5)
        Legion::Settings.with_overlay(extensions: { shutdown_timeout: 5 }) { result << service.drain_extensions }
      end
    end.new
    active << actor
    begin_stop << true
    expect(result.pop(timeout: 2)).to be(false)
    expect(host.drain_extensions).to be(true)
    expect(active).to be_empty
  ensure
    begin_stop << true
  end

  def subscription(callback:, **)
    channel = Legion::Transport::InProcess::Channel.new
    queue = Legion::Transport::InProcess::Queue.new(channel, "drain-#{SecureRandom.uuid}")
    exchange = channel.exchange("drain-#{SecureRandom.uuid}")
    queue.bind(exchange, routing_key: 'drain.work')
    actor = Legion::Extensions::Actors::Subscription.allocate
    actor.instance_variable_set(:@queue, queue)
    target = Module.new
    target.define_singleton_method(:work) { |**| callback.call }
    allow(actor).to receive_messages(lex_name: 'drain', runner_name: 'worker', runner_class: target,
                                     use_runner?: false, process_message: { function: :work }, find_function: :work)
    acknowledgements = Queue.new
    allow(queue).to receive(:acknowledge).and_wrap_original do |method, *args|
      acknowledgements << channel.open?
      method.call(*args)
    end
    delivery = nil
    allow(queue).to receive(:subscribe).and_wrap_original do |method, **options, &handler|
      delivery = handler
      method.call(**options, &handler)
    end
    actor.subscribe
    active << actor
    [actor, channel, exchange, delivery, acknowledgements]
  end

  it 'protects delivery and acknowledgement on an in-process subscription, then closes the channel' do
    actor, channel, exchange, delivery, acknowledgements = subscription(callback: method(:hold_callback))
    worker = Thread.new { exchange.publish('{}', routing_key: 'drain.work') }
    expect(entered.pop(timeout: 3)).to be(true)
    expect(quick_drain).to be(false)
    expect(active).to include(actor)
    expect(channel).to be_open
    delivery.call(nil, nil, '{}')
    expect(entered).to be_empty
    release << true
    expect(worker.join(3)).not_to be_nil
    expect(host.drain_extensions).to be(true)
    expect(acknowledgements.pop(timeout: 2)).to be(true)
    expect(channel).not_to be_open
  ensure
    release << true
    worker&.join(3)
    actor&.cancel
    channel&.close if channel&.open?
  end

  it 'never waits for a subscription to cancel itself and leaves channel closure to the external retry' do
    result = Queue.new
    callback = proc do
      Legion::Settings.with_overlay(extensions: { shutdown_timeout: 8 }) { result << host.drain_extensions }
    end
    actor, channel, exchange, _delivery, acknowledgements = subscription(callback: callback)
    worker = Thread.new { exchange.publish('{}', routing_key: 'drain.work') }
    expect(result.pop(timeout: 2)).to be(false)
    expect(worker.join(2)).not_to be_nil
    expect(acknowledgements.pop(timeout: 2)).to be(true)
    expect(channel).to be_open
    expect(host.drain_extensions).to be(true)
    expect(channel).not_to be_open
  ensure
    worker&.join(3)
    actor&.cancel
    channel&.close if channel&.open?
  end
end
