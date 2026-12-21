# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/in_process'

RSpec.describe Legion::Extensions::Actors::Subscription, '#subscribe' do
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
