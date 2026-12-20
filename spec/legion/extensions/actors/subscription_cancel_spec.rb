# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/in_process'

RSpec.describe Legion::Extensions::Actors::Subscription, '#cancel' do
  subject(:actor) { described_class.allocate }

  let(:channel) { Legion::Transport::InProcess::Channel.new }
  let(:queue) { Legion::Transport::InProcess::Queue.new(channel, "cancel-#{SecureRandom.uuid}") }

  before { actor.instance_variable_set(:@queue, queue) }
  after { channel.close if channel.open? }

  it 'cancels an in-process subscription and allows repeated shutdown' do
    consumer = queue.subscribe { |_delivery, _properties, _payload| nil }
    actor.instance_variable_set(:@consumer, consumer)
    expect(actor.cancel).to be(true)
    expect(consumer).to be_cancelled
    expect(channel).not_to be_open
    expect(actor.cancel).to be(true)
  end

  it 'leaves the shared channel alone when no subscription was established' do
    expect(actor.cancel).to be(true)
    expect(channel).to be_open
  end

  it 'closes only a dedicated channel left behind by a failed prepare' do
    dedicated = Legion::Transport::InProcess::Channel.new
    actor.instance_variable_set(:@dedicated_channel, dedicated)
    expect(actor.cancel).to be(true)
    expect(dedicated).not_to be_open
    expect(channel).to be_open
  end
end
