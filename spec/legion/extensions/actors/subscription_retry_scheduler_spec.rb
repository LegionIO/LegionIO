# frozen_string_literal: true

require 'spec_helper'
require 'bunny'
require 'legion/transport/in_process'
require 'legion/extensions/actors/subscription'

class SubscriptionRetrySchedulerTask
  attr_reader :delay

  def initialize(delay, &block)
    @delay = delay
    @block = block
  end

  def add_observer(&observer)
    @observer = observer
    self
  end

  def execute
    self
  end

  def cancel
    return false if @finished || @running

    @cancelled = true
    finish
    true
  end

  def run
    return if @cancelled

    @running = true
    @block.call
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

class SubscriptionRetryBrokerChannel < Bunny::Channel
  attr_reader :queues, :acknowledged, :rejected

  def initialize(exchange)
    super(Bunny.new(host: '127.0.0.1', user: 'guest', pass: 'guest'), 1)
    @exchange = exchange
    @queues = []
  end

  def queue_declare(name, options = {})
    @queues << [name, options]
    Struct.new(:queue).new(name)
  end

  def queue(name, options = {})
    queue_declare(name, options)
    Struct.new(:name).new(name)
  end

  def acknowledge(tag)
    @acknowledged = tag
  end

  def open?
    true
  end

  def reject(tag, requeue)
    @rejected = [tag, requeue]
  end

  def default_exchange
    @exchange
  end
end

RSpec.describe Legion::Extensions::Actors::Subscription, 'scheduled retries' do
  let(:actor) { described_class.allocate }
  let(:channel) { double('channel', open?: true) }
  let(:exchange) { double('exchange') }
  let(:queue) { double('queue', channel: channel, name: 'actors.retry') }
  let(:log) { double('log', debug: nil, info: nil, warn: nil) }
  let(:delivery) { double('delivery', delivery_tag: 7) }
  let(:metadata) do
    double('metadata', headers: { 'x-retry-count' => 0 }, content_type: 'application/json', content_encoding: nil)
  end

  before do
    actor.send(:initialize_actor_lifecycle)
    actor.instance_variable_set(:@queue, queue)
    allow(actor).to receive_messages(queue: queue, lex_name: 'test', log: log)
    allow(channel).to receive(:default_exchange).and_return(exchange)
    allow(Legion::Settings).to receive(:dig).and_return(nil)
    allow(queue).to receive(:acknowledge)
    allow(queue).to receive(:reject)
    allow(channel).to receive(:acknowledge)
    allow(channel).to receive(:reject)
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :accepted, accepted: true)
    allow(Concurrent::ScheduledTask).to receive(:new).and_call_original
  end

  after do
    actor.cancel
    actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)
  end

  it 'reserves a retry before the callback returns and settles after publication' do
    scheduled = nil
    allow(Concurrent::ScheduledTask).to receive(:new).with(a_kind_of(Numeric)) do |delay, &block|
      scheduled = SubscriptionRetrySchedulerTask.new(delay, &block)
    end

    actor.send(:reject_or_retry, delivery, metadata, 'payload')

    expect(scheduled.delay).to eq(1)
    expect(Legion::Transport::Publisher).not_to have_received(:publish)
    expect(channel).not_to have_received(:acknowledge)

    scheduled.run

    expect(Legion::Transport::Publisher).to have_received(:publish).with(
      exchange:  exchange,
      payload:   'payload',
      envelope:  {
        routing_key:      'actors.retry',
        headers:          { 'x-retry-count' => 1 },
        content_type:     'application/json',
        content_encoding: nil,
        persistent:       true
      },
      mandatory: true
    )
    expect(channel).to have_received(:acknowledge).with(7)
  end

  it 'uses a durable TTL and dead-letter queue before acknowledging Bunny deliveries' do
    broker_channel = SubscriptionRetryBrokerChannel.new(exchange)
    broker_queue = double('broker queue', channel: broker_channel, name: 'actors.retry')
    actor.instance_variable_set(:@queue, broker_queue)
    broker_delivery = double('broker delivery', delivery_tag: 7, channel: broker_channel)
    allow(actor).to receive(:create_retry_publisher_channel).and_return(broker_channel)
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :accepted, accepted: true)
    allow(broker_queue).to receive(:acknowledge)
    allow(broker_queue).to receive(:reject)

    actor.send(:reject_or_retry, broker_delivery, metadata, 'payload')

    expect(broker_channel.queues).to eq([
                                          [
                                            'legion.retry.v2.54294354f28e549801f6ce645d5da10d.1.1000',
                                            {
                                              durable:     true,
                                              auto_delete: false,
                                              arguments:   {
                                                'x-queue-type':              'quorum',
                                                'x-message-ttl':             1000,
                                                'x-expires':                 64_000,
                                                'x-dead-letter-strategy':    'at-least-once',
                                                'x-dead-letter-exchange':    '',
                                                'x-dead-letter-routing-key': 'actors.retry',
                                                'x-overflow':                'reject-publish'
                                              }
                                            }
                                          ]
                                        ])
    expect(Legion::Transport::Publisher).to have_received(:publish).with(
      exchange:          broker_channel.default_exchange,
      payload:           'payload',
      envelope:          {
        routing_key:      'legion.retry.v2.54294354f28e549801f6ce645d5da10d.1.1000',
        headers:          { 'x-retry-count' => 1 },
        content_type:     'application/json',
        content_encoding: nil,
        persistent:       true
      },
      publisher_confirm: true,
      mandatory:         true
    )
    expect(broker_channel.acknowledged).to eq(7)
  end

  it 'requeues the original Bunny delivery after a definite publisher rejection' do
    broker_channel = SubscriptionRetryBrokerChannel.new(exchange)
    actor.instance_variable_set(:@queue, double('broker queue', channel: broker_channel, name: 'actors.retry'))
    broker_delivery = double('broker delivery', delivery_tag: 7, channel: broker_channel)
    allow(actor).to receive(:create_retry_publisher_channel).and_return(broker_channel)
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :nacked, accepted: false)

    actor.send(:reject_or_retry, broker_delivery, metadata, 'payload')

    expect(broker_channel.rejected).to eq([7, true])
    expect(broker_channel.acknowledged).to be_nil
  end

  it 'dead-letters the original when retry queue declaration is refused' do
    broker_channel = SubscriptionRetryBrokerChannel.new(exchange)
    actor.instance_variable_set(:@queue, double('broker queue', channel: broker_channel, name: 'actors.retry'))
    broker_delivery = double('broker delivery', delivery_tag: 7, channel: broker_channel)
    allow(actor).to receive(:create_retry_publisher_channel).and_return(broker_channel)
    refusal = Bunny::AccessRefused.new('retry queue refused', broker_channel, nil)
    allow(broker_channel).to receive(:queue_declare).and_raise(refusal)

    actor.send(:reject_or_retry, broker_delivery, metadata, 'payload')

    expect(broker_channel.rejected).to eq([7, false])
    expect(broker_channel.acknowledged).to be_nil
  end

  it 'keeps the original Bunny delivery recoverable when publisher handoff is ambiguous' do
    broker_channel = SubscriptionRetryBrokerChannel.new(exchange)
    broker_queue = double('broker queue', channel: broker_channel, name: 'actors.retry')
    actor.instance_variable_set(:@queue, broker_queue)
    broker_delivery = double('broker delivery', delivery_tag: 7, channel: broker_channel)
    allow(actor).to receive(:create_retry_publisher_channel).and_return(broker_channel)
    allow(broker_queue).to receive(:acknowledge)
    allow(broker_channel).to receive(:queue_declare).and_raise(IOError, 'connection lost')

    actor.send(:reject_or_retry, broker_delivery, metadata, 'payload')

    expect(broker_channel.acknowledged).to be_nil
    expect(broker_channel.rejected).to be_nil
    expect(broker_queue).not_to have_received(:acknowledge)
  end

  it 'does not settle a definite rejection while the captured channel is recovering' do
    broker_channel = SubscriptionRetryBrokerChannel.new(exchange)
    broker_queue = double('broker queue', channel: broker_channel, name: 'actors.retry')
    actor.instance_variable_set(:@queue, broker_queue)
    broker_delivery = double('broker delivery', delivery_tag: 7, channel: broker_channel)
    allow(actor).to receive(:create_retry_publisher_channel).and_return(broker_channel)
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :nacked, accepted: false)
    allow(broker_channel.connection).to receive(:recovering_from_network_failure?).and_return(true)

    actor.send(:reject_or_retry, broker_delivery, metadata, 'payload')

    expect(broker_channel.rejected).to be_nil
    expect(broker_channel.acknowledged).to be_nil
    expect(broker_queue).not_to receive(:reject)
  end

  it 'releases the delivery callback worker while a retry waits' do
    scheduled = nil
    callback = nil
    runner = double('runner')
    allow(Concurrent::ScheduledTask).to receive(:new).with(a_kind_of(Numeric)) do |delay, &block|
      scheduled = SubscriptionRetrySchedulerTask.new(delay, &block)
    end
    allow(runner).to receive(:insert).and_raise(StandardError, 'runner failed')
    allow(actor).to receive_messages(
      delay_start: 0, manual_ack: true, use_runner?: false, runner_class: runner,
      find_function: :insert, process_message: {}, check_region_affinity: :local, handle_exception: nil
    )
    allow(Legion::Transport::Connection).to receive(:lite_mode?).and_return(true)
    allow(queue).to receive(:subscribe) do |**_options, &block|
      callback = block
      double('consumer', cancel: nil)
    end

    actor.subscribe
    callback.call(delivery, metadata, 'payload')

    expect(scheduled).not_to be_nil
    expect(Legion::Transport::Publisher).not_to have_received(:publish)
    expect(channel).not_to have_received(:acknowledge)

    scheduled.run

    expect(Legion::Transport::Publisher).to have_received(:publish)
    expect(channel).to have_received(:acknowledge).with(7)
  end

  it 'dead-letters after a failed scheduled publication' do
    scheduled = nil
    allow(Concurrent::ScheduledTask).to receive(:new).with(a_kind_of(Numeric)) do |delay, &block|
      scheduled = SubscriptionRetrySchedulerTask.new(delay, &block)
    end
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :failed, accepted: false)

    actor.send(:reject_or_retry, delivery, metadata, 'payload')
    scheduled.run

    expect(channel).to have_received(:reject).with(7, false)
    expect(channel).not_to have_received(:acknowledge)
  end

  it 'dead-letters terminal retries without scheduling or republishing' do
    terminal_metadata = double(
      'metadata',
      headers:          { 'x-retry-count' => 2 },
      content_type:     'application/json',
      content_encoding: nil
    )

    actor.send(:reject_or_retry, delivery, terminal_metadata, 'payload')

    expect(queue).to have_received(:reject).with(7, requeue: false)
    expect(queue).not_to have_received(:acknowledge)
    expect(Legion::Transport::Publisher).not_to have_received(:publish)
  end

  it 'leaves a pending delivery unsettled when stopping cancels the timer' do
    scheduled = nil
    allow(Concurrent::ScheduledTask).to receive(:new).with(a_kind_of(Numeric)) do |delay, &block|
      scheduled = SubscriptionRetrySchedulerTask.new(delay, &block)
    end

    actor.send(:reject_or_retry, delivery, metadata, 'payload')
    actor.cancel

    expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)).to be true
    expect(scheduled).not_to be_nil
    expect(Legion::Transport::Publisher).not_to have_received(:publish)
    expect(channel).not_to have_received(:acknowledge)
    expect(channel).not_to have_received(:reject)
  end

  it 'waits for a retry callback that has already started before stopping' do
    scheduled = nil
    entered = Concurrent::Event.new
    release = Concurrent::Event.new
    allow(Concurrent::ScheduledTask).to receive(:new).with(a_kind_of(Numeric)) do |delay, &block|
      scheduled = SubscriptionRetrySchedulerTask.new(delay, &block)
    end
    allow(Legion::Transport::Publisher).to receive(:publish) do
      entered.set
      release.wait
      { status: :accepted, accepted: true }
    end

    actor.send(:reject_or_retry, delivery, metadata, 'payload')
    worker = Thread.new { scheduled.run }
    expect(entered.wait(2)).to be true

    actor.cancel
    expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 0.05)).to be false

    release.set
    worker.join(2)
    expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)).to be true
    expect(channel).to have_received(:acknowledge).with(7)
  ensure
    release&.set
    worker&.join(2)
  end

  it 'does not acknowledge an accepted handoff while the captured Bunny channel is recovering' do
    broker_channel = SubscriptionRetryBrokerChannel.new(exchange)
    actor.instance_variable_set(:@queue, double('broker queue', channel: broker_channel, name: 'actors.retry'))
    broker_delivery = double('broker delivery', delivery_tag: 7, channel: broker_channel)
    allow(actor).to receive(:create_retry_publisher_channel).and_return(broker_channel)
    allow(broker_channel.connection).to receive(:recovering_from_network_failure?).and_return(true)

    actor.send(:reject_or_retry, broker_delivery, metadata, 'payload')

    expect(broker_channel.acknowledged).to be_nil
    expect(broker_channel.rejected).to be_nil
  end

  context 'with native local delivery ownership' do
    let(:channel) { Legion::Transport::InProcess::Channel.new }
    let(:exchange) { Legion::Transport::InProcess::Exchange.new(channel, :direct, '') }
    let(:queue) { Legion::Transport::InProcess::Queue.new(channel, "retry-spec-#{SecureRandom.uuid}") }
    let(:scheduled_tasks) { [] }

    around do |example|
      settings = Legion::Settings.loader.settings
      transport_present = settings.key?(:transport)
      previous_transport = settings[:transport]
      begin
        settings[:transport] = Legion::Transport::Settings.default
        example.run
      ensure
        if transport_present
          settings[:transport] = previous_transport
        else
          settings.delete(:transport)
        end
      end
    end

    before do
      allow(channel).to receive(:acknowledge).and_call_original
      allow(channel).to receive(:reject).and_call_original
      allow(Legion::Transport::Publisher).to receive(:publish).and_call_original
      allow(Concurrent::ScheduledTask).to receive(:new).with(a_kind_of(Numeric)) do |delay, &block|
        SubscriptionRetrySchedulerTask.new(delay, &block).tap { |task| scheduled_tasks << task }
      end
    end

    after { channel.close }

    it 'redelivers the payload and incremented retry header, then releases the original delivery' do
      received = []
      consumer = queue.subscribe(manual_ack: true) do |info, properties, payload|
        if properties.headers['x-retry-count'] == 0
          actor.send(:reject_or_retry, info, properties, payload)
        else
          received << [payload, properties.headers, properties.content_type]
          channel.acknowledge(info.delivery_tag)
        end
      end
      exchange.publish('payload', routing_key: queue.name, headers: { 'x-retry-count' => 0 }, content_type: 'application/json')
      expect(received).to be_empty

      scheduled_tasks.fetch(0).run
      consumer.cancel

      expect(received).to eq([['payload', { 'x-retry-count' => 1 }, 'application/json']])
      expect(Legion::Transport::Local.queue_depth(queue.name)).to eq(0)
    ensure
      consumer&.cancel
    end

    it 'does not report acceptance when the retry destination no longer exists' do
      queue.delete

      accepted = actor.send(:republish_with_retry_count, metadata: metadata, payload: 'payload',
                                                       retry_count: 1, queue: queue, channel: channel)

      expect(accepted).to be false
    end

    it 'leaves the original message recoverable when its queue channel changes before the timer runs' do
      consumer = queue.subscribe(manual_ack: true) do |info, properties, payload|
        actor.send(:reject_or_retry, info, properties, payload)
      end
      exchange.publish('payload', routing_key: queue.name, headers: { 'x-retry-count' => 0 })
      replacement = Legion::Transport::InProcess::Channel.new
      queue.instance_variable_set(:@channel, replacement)

      scheduled_tasks.fetch(0).run
      consumer.cancel
      recovered = []
      recovery_consumer = queue.subscribe(manual_ack: true) do |info, properties, payload|
        recovered << [payload, properties.headers, info.redelivered]
        replacement.acknowledge(info.delivery_tag)
      end

      expect(recovered).to eq([['payload', { 'x-retry-count' => 0 }, true]])
      expect(Legion::Transport::Publisher).not_to have_received(:publish)
      expect(channel).not_to have_received(:acknowledge)
    ensure
      consumer&.cancel
      recovery_consumer&.cancel
      replacement&.close
    end

    it 'settles retry publication before local cancellation requeues ownership' do
      second_channel = Legion::Transport::InProcess::Channel.new
      second_queue = Legion::Transport::InProcess::Queue.new(second_channel, queue.name)
      callback_entered = Concurrent::Event.new
      callback_release = Concurrent::Event.new
      publication_entered = Concurrent::Event.new
      publication_release = Concurrent::Event.new
      delivered = Queue.new
      actor.send(:initialize_actor_lifecycle)
      actor.instance_variable_set(:@queue, queue)

      actor_consumer = queue.subscribe(manual_ack: true) do |info, properties, payload|
        actor.send(:reject_or_retry, info, properties, payload)
        callback_entered.set
        callback_release.wait
      end
      actor.instance_variable_set(:@consumer, actor_consumer)
      second_consumer = second_queue.subscribe(manual_ack: true) do |info, properties, payload|
        delivered << [payload, properties.headers]
        second_channel.acknowledge(info.delivery_tag)
      end

      allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |original, **options|
        publication_entered.set
        publication_release.wait
        original.call(**options)
      end
      producer = Thread.new do
        exchange.publish('payload', routing_key: queue.name, headers: { 'x-retry-count' => 0 })
      end
      expect(callback_entered.wait(2)).to be true
      retry_worker = Thread.new { scheduled_tasks.fetch(0).run }
      expect(publication_entered.wait(2)).to be true

      actor.cancel
      expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 0.05)).to be false

      publication_release.set
      expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 0.05)).to be false
      callback_release.set
      expect(actor.await_stopped(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)).to be true
      expect { producer.value }.not_to raise_error
      expect { retry_worker.value }.not_to raise_error

      expect(delivered.pop).to eq(['payload', { 'x-retry-count' => 1 }])
      expect(Legion::Transport::Local.queue_depth(queue.name)).to eq(0)
    ensure
      publication_release&.set
      callback_release&.set
      retry_worker&.join(2)
      producer&.join(2)
      actor_consumer&.cancel
      second_consumer&.cancel
      second_channel&.close
    end
  end
end
