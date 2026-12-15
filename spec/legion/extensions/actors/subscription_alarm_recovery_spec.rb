# frozen_string_literal: true

require 'spec_helper'
require 'bunny'
require 'legion/extensions/actors/subscription'

class SubscriptionAlarmTask
  def initialize(_delay, &operation)
    @operation = operation
  end

  def add_observer(&observer)
    @observer = observer
  end

  def execute
    self
  end

  def cancel
    return false if @running || @finished

    @cancelled = true
    finish
    true
  end

  def run
    return if @cancelled || @finished

    @running = true
    @operation.call
  ensure
    @running = false
    finish
  end

  private

  def finish
    return if @finished

    @finished = true
    @observer&.call(Time.now, nil, nil)
  end
end

RSpec.describe Legion::Extensions::Actors::Subscription, 'broker alarm recovery' do
  let(:tasks) { [] }
  let(:blocked) { true }
  let(:session) { double('session', blocked?: blocked, open?: true, recovering_from_network_failure?: false) }
  let(:pool) { double('delivery pool', running?: false, threads: []) }
  let(:consumers) { {} }
  let(:received) { [] }
  let(:acknowledged) { [] }
  let(:channel) { double('channel', open?: true, work_pool: pool, consumers: consumers, connection: session, prefetch: nil) }
  let(:queue) { double('queue', channel: channel, name: 'alarm.work') }
  let(:queue_class) { double('queue class', new: queue) }
  let(:runner) do
    output = received
    Module.new do
      define_singleton_method(:perform) do |value:, **|
        output << value
        { success: true }
      end
    end
  end
  let(:actor_class) do
    Class.new(described_class) do
      use_runner false
      def function
        :perform
      end
    end
  end
  let(:actor) { actor_class.allocate }

  before do
    allow(Legion::Transport::Connection).to receive_messages(lite_mode?: false, session: session)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:client).and_return(name: 'alarm-spec')
    allow(actor).to receive_messages(queue: queue_class, runner_class: runner, runner_name: 'work', lex_name: 'alarm',
                                     log: double('logger', debug: nil, info: nil, warn: nil, error: nil))
    allow(actor).to receive(:handle_exception)
    allow(actor).to receive(:create_dedicated_channel).and_return(channel)
    allow(channel).to receive(:close)
    allow(channel).to receive(:basic_cancel) { |tag| consumers.delete(tag) }
    allow(channel).to receive(:delete_recorded_consumer)
    allow(queue).to receive(:subscribe_with) { |consumer| consumers[consumer.consumer_tag] = consumer }
    allow(queue).to receive(:acknowledge) { |tag| acknowledged << tag }
    allow(Concurrent::ScheduledTask).to receive(:new).and_call_original
    allow(Concurrent::ScheduledTask).to receive(:new).with(Numeric) do |delay, &operation|
      SubscriptionAlarmTask.new(delay, &operation).tap { |task| tasks << task }
    end
  end

  after do
    actor.cancel
    expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)).to be true
    actor.close
  end

  def deliver(value:)
    consumer = consumers.values.fetch(0)
    delivery = Struct.new(:delivery_tag, :routing_key).new(7, 'alarm.runners.work.perform')
    metadata = Struct.new(:content_type, :content_encoding, :headers).new('application/json', nil, {})
    consumer.call(delivery, metadata, Legion::JSON.dump({ value: value }))
  end

  it 'retains full activation intent through repeated blocked recovery and consumes after unblock' do
    actor.send(:initialize)
    actor.prepare
    actor.activate
    actor.activate
    expect(queue_class).not_to have_received(:new)
    expect(actor).not_to have_received(:create_dedicated_channel)

    tasks.fetch(0).run
    expect(consumers).to be_empty
    allow(session).to receive(:blocked?).and_return(false)
    tasks.fetch(1).run
    actor.activate
    actor.prepare
    expect(consumers.size).to eq(1)
    deliver(value: 'resumed')
    expect(received).to eq(['resumed'])
    expect(acknowledged).to eq([7])
  end

  context 'when the alarm arrives after initialization' do
    let(:blocked) { false }

    it 'defers preparation without opening a dedicated channel and activates after unblock' do
      actor.send(:initialize)
      allow(session).to receive(:blocked?).and_return(true)
      actor.prepare
      actor.activate
      expect(actor).not_to have_received(:create_dedicated_channel)
      allow(session).to receive(:blocked?).and_return(false)
      tasks.fetch(0).run
      deliver(value: 'prepared after alarm')
      expect(received).to eq(['prepared after alarm'])
    end

    it 'retains a partially created channel and resumes without leaking a replacement' do
      actor.send(:initialize)
      allow(actor).to receive(:create_dedicated_channel) do
        allow(session).to receive(:blocked?).and_return(true)
        channel
      end
      actor.prepare
      actor.activate
      expect(consumers).to be_empty
      allow(session).to receive(:blocked?).and_return(false)
      tasks.fetch(0).run
      expect(actor).to have_received(:create_dedicated_channel).once
      deliver(value: 'same channel')
      expect(received).to eq(['same channel'])
    end

    it 'defers activation of an already prepared consumer until the alarm clears' do
      actor.send(:initialize)
      actor.prepare
      allow(session).to receive(:blocked?).and_return(true)
      actor.activate
      expect(consumers).to be_empty
      allow(session).to receive(:blocked?).and_return(false)
      tasks.fetch(0).run
      deliver(value: 'activation resumed')
      expect(received).to eq(['activation resumed'])
    end

    it 'cancels an ambiguous activation before retrying its consumer tag' do
      actor.send(:initialize)
      actor.prepare
      first_attempt = true
      allow(queue).to receive(:subscribe_with) do |consumer|
        raise 'duplicate consumer tag' if consumers.key?(consumer.consumer_tag)

        consumers[consumer.consumer_tag] = consumer
        next unless first_attempt

        first_attempt = false
        allow(session).to receive(:blocked?).and_return(true)
        raise Timeout::Error, 'consume confirmation timed out'
      end
      actor.activate
      allow(session).to receive(:blocked?).and_return(false)
      tasks.fetch(0).run
      expect(channel).to have_received(:basic_cancel).once
      expect(consumers.size).to eq(1)
      deliver(value: 'uncertain activation recovered')
      expect(received).to eq(['uncertain activation recovered'])
    end

    it 'propagates an activation failure unrelated to an alarm' do
      actor.send(:initialize)
      actor.prepare
      allow(queue).to receive(:subscribe_with).and_raise(IOError, 'consumer refused')

      expect { actor.activate }.to raise_error(IOError, 'consumer refused')
      expect(tasks).to be_empty
      expect(consumers).to be_empty
    end

    it 'reports a non-alarm preparation failure without starting alarm retries' do
      actor.send(:initialize)
      failure = IOError.new('permission denied')
      allow(actor).to receive(:create_dedicated_channel).and_raise(failure)
      actor.prepare
      actor.activate
      expect(actor).to have_received(:handle_exception).with(failure, level: :fatal)
      expect(tasks).to be_empty
      expect(consumers).to be_empty
    end
  end

  it 'recovers a timeout accompanied by an actual broker alarm' do
    allow(session).to receive(:blocked?).and_return(false)
    allow(queue_class).to receive(:new) do
      allow(session).to receive(:blocked?).and_return(true)
      raise Timeout::Error, 'channel open timed out'
    end
    actor.send(:initialize)
    actor.prepare
    actor.activate
    allow(queue_class).to receive(:new).and_return(queue)
    allow(session).to receive(:blocked?).and_return(false)
    tasks.fetch(0).run
    deliver(value: 'timeout recovered')
    expect(received).to eq(['timeout recovered'])
  end

  it 'cancels scheduled startup without creating a consumer after unblock' do
    actor.send(:initialize)
    actor.prepare
    actor.activate
    actor.cancel
    expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)).to be true
    allow(session).to receive(:blocked?).and_return(false)
    tasks.each(&:run)
    actor.prepare
    actor.activate
    expect(consumers).to be_empty
    expect(queue_class).not_to have_received(:new)
    expect(actor).not_to have_received(:create_dedicated_channel)
  end

  it 'retains in-flight startup ownership until cancellation can close the partial channel' do
    entered = Concurrent::Event.new
    release = Concurrent::Event.new
    actor.send(:initialize)
    actor.prepare
    actor.activate
    allow(session).to receive(:blocked?).and_return(false)
    allow(actor).to receive(:create_dedicated_channel) do
      entered.set
      release.wait
      channel
    end
    recovery = Thread.new { tasks.fetch(0).run }
    expect(entered.wait(2)).to be true
    actor.cancel
    expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC))).to be false
    expect(channel).not_to have_received(:close)
    release.set
    recovery.join(2)
    expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)).to be true
    actor.close
    expect(channel).to have_received(:close)
    expect(consumers).to be_empty
  ensure
    release&.set
    recovery&.join(2)
  end
end
