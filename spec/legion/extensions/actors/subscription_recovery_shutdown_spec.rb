# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/actors/subscription'
require 'bunny'
require 'stringio'

RSpec.describe Legion::Extensions::Actors::Subscription, 'shutdown during Bunny recovery' do
  let(:connection) { Bunny.new(logger: Logger.new(StringIO.new)) }
  let(:pool) { Bunny::ConsumerWorkPool.new(1, false, 0.05) }
  let(:channel) { Bunny::Channel.new(connection, nil, work_pool: pool) }
  let(:consumer) { Bunny::Consumer.new(channel, 'shutdown.recovery', 'shutdown-consumer', false) }
  let(:actor) { described_class.allocate }
  let(:wire_events) { [] }

  before do
    connection.instance_variable_set(:@channel_id_allocator, Bunny::ChannelIdAllocator.new(16))
    allow(connection).to receive(:send_frame) do |frame|
      case frame.payload.unpack1('N')
      when AMQ::Protocol::Basic::Consume.index
        wire_events << :consume
        channel.handle_method(AMQ::Protocol::Basic::ConsumeOk.new(consumer.consumer_tag))
      when AMQ::Protocol::Basic::Cancel.index
        wire_events << :cancel
        channel.handle_method(AMQ::Protocol::Basic::CancelOk.new(consumer.consumer_tag))
      else
        raise "unexpected wire method: #{frame.payload.unpack1('N')}"
      end
    end
    channel.instance_variable_set(:@status, :open)
    channel.basic_consume_with(consumer)
    actor.send(:initialize_actor_lifecycle)
    actor.instance_variable_set(:@consumer, consumer)
    actor.instance_variable_set(:@dedicated_channel, channel)
    actor.instance_variable_set(:@delivery_pool, pool)
  end

  after do
    connection.instance_variable_set(:@recovering_from_network_failure, false)
    actor.instance_variable_get(:@cancel_thread)&.join(2)
    [pool, channel.work_pool].uniq.each do |work_pool|
      work_pool.shutdown
      work_pool.threads.each { |thread| thread.join(2) }
    end
  end

  def drain_deadline
    ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2
  end

  it 'does not restart a worker pool when a captured consumer is replayed after closed-channel cancellation' do
    captured_consumer = connection.topology_registry.filtered_consumers.fetch(0)
    channel.send(:closed!)

    actor.cancel

    expect(actor.await_stopped(deadline: drain_deadline)).to be true
    expect do
      connection.recover_consumer(captured_consumer)
    end.to raise_error(Bunny::ChannelAlreadyClosed)
    expect(channel.work_pool.running?).to be false
    expect(channel.work_pool.threads).to all(satisfy { |thread| !thread.alive? })
    expect(channel.consumers).to be_empty
    expect(connection.topology_registry.consumers).to be_empty
    expect(wire_events).to eq([:consume])
  end

  it 'retains the actor until a captured in-flight recovery is cancelled on a later attempt' do
    captured_consumer = connection.topology_registry.filtered_consumers.fetch(0)
    connection.instance_variable_set(:@recovering_from_network_failure, true)
    channel.recovering!

    actor.cancel

    expect(actor.await_stopped(deadline: drain_deadline)).to be false
    expect { actor.close }.to raise_error(ThreadError, /have not stopped/)

    connection.recover_consumer(captured_consumer)
    expect(channel.work_pool.running?).to be true
    channel.instance_variable_set(:@status, :open)
    connection.instance_variable_set(:@recovering_from_network_failure, false)

    actor.cancel

    expect(actor.await_stopped(deadline: drain_deadline)).to be true
    expect(channel.work_pool.running?).to be false
    expect(channel.work_pool.threads).to all(satisfy { |thread| !thread.alive? })
    expect(channel.consumers).to be_empty
    expect(connection.topology_registry.consumers).to be_empty
    expect(wire_events).to eq(%i[consume consume cancel])
  end
end
