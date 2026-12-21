# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/in_process'

RSpec.describe Legion::Extensions::Actors::Subscription, '#subscribe' do
  it 'uses the registered delivery retry timings without enabling the Fleet CLI' do
    expect(Legion::Settings[:fleet][:transport]).to include(retry_base_delay_seconds: 1, retry_max_delay_seconds: 30)
    actor = described_class.allocate
    queue = double('queue', acknowledge: true)
    actor.instance_variable_set(:@queue, queue)
    allow(actor).to receive_messages(lex_name: 'synapse', republish_with_retry_count: true)
    allow(actor).to receive(:sleep)

    Legion::Settings.with_overlay(fleet: { transport: { retry_base_delay_seconds: 0 } }) do
      actor.send(:reject_or_retry, double(delivery_tag: 123), double(headers: {}), 'test')
    end
    expect(actor).to have_received(:sleep).with(0)
    expect(queue).to have_received(:acknowledge).with(123)
  end

  it 'delays Lite registration until activation and owns only the dedicated channel' do
    session = Legion::Transport::InProcess::Session.new.start
    shared = session.create_channel
    dedicated = session.create_channel
    queue = Legion::Transport::InProcess::Queue.new(shared, "pooled-#{SecureRandom.uuid}")
    exchange = shared.exchange("source-#{SecureRandom.uuid}")
    queue.bind(exchange, routing_key: 'test.report')
    actor = described_class.allocate
    receiver = Module.new
    delivered = []
    receiver.define_singleton_method(:report) { |**message| delivered << message }
    allow(actor).to receive_messages(lex_name: 'synapse', runner_name: 'report', use_runner?: false, runner_class: receiver,
                                     transport_lite_mode?: true, create_dedicated_channel: dedicated, queue: double(new: queue))
    allow(queue).to receive(:acknowledge).and_call_original
    expect(queue).to receive(:subscribe).once.and_call_original
    expect(actor).not_to receive(:reject_or_retry)

    actor.prepare
    body = Legion::JSON.dump({ function: 'report' })
    exchange.publish(body, routing_key: 'test.report', correlation_id: 'before')
    expect(delivered).to be_empty
    2.times { actor.activate }
    exchange.publish(body, routing_key: 'test.report', correlation_id: 'after')
    expect(delivered.map { |entry| entry[:correlation_id] }).to eq(%w[before after])
    expect(queue).to have_received(:acknowledge).twice
    actor.cancel
    expect(dedicated).not_to be_open
    expect(shared).to be_open
    exchange.publish(body, routing_key: 'test.report', correlation_id: 'cancelled')
    expect(delivered.size).to eq(2)
  ensure
    session&.close
  end

  it 'releases the channel and propagates a failed queue preparation' do
    dedicated = Legion::Transport::InProcess::Channel.new
    actor = described_class.allocate
    queue_class = double('queue class')
    allow(queue_class).to receive(:new).and_raise(IOError, 'unavailable')
    allow(actor).to receive_messages(create_dedicated_channel: dedicated, queue: queue_class)

    expect { actor.prepare }.to raise_error(IOError, 'unavailable')
    expect(dedicated).not_to be_open
  ensure
    dedicated&.close
  end

  it 'decodes a Lite delivery with the actual message properties and acknowledges the delivery tag' do
    channel = Legion::Transport::InProcess::Channel.new
    queue = Legion::Transport::InProcess::Queue.new(channel, "delivery-#{SecureRandom.uuid}")
    exchange = channel.exchange("peer-#{SecureRandom.uuid}")
    queue.bind(exchange, routing_key: 'peer.query')
    received = []
    receiver = Module.new
    receiver.define_singleton_method(:receive_peer) { |**fields| received << fields }
    actor = described_class.allocate
    actor.instance_variable_set(:@queue, queue)
    allow(actor).to receive_messages(lex_name: 'mesh', runner_name: 'preferences', use_runner?: false, runner_class: receiver)
    allow(queue).to receive(:acknowledge).and_call_original
    expect(actor).not_to receive(:reject_or_retry)

    actor.subscribe
    exchange.publish(Legion::JSON.dump({ function: 'receive_peer', count: 2 }),
                     routing_key: 'peer.query', content_type: 'application/json',
                     correlation_id: 'round-trip', message_id: 'sample-delivery', headers: { 'locale' => 'en' })

    expect(received).to contain_exactly(hash_including(count: 2, routing_key: 'peer.query', locale: 'en',
                                                       correlation_id: 'round-trip', message_id: 'sample-delivery'))
    expect(queue).to have_received(:acknowledge).with(a_kind_of(Integer)).once
  ensure
    actor&.cancel
    channel&.close if channel&.open?
  end
end
