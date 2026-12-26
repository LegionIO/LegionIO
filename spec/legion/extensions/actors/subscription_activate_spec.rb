# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Legion::Extensions::Actors::Subscription#activate' do
  let(:actor) { Legion::Extensions::Actors::Subscription.allocate }
  let(:channel) { double('channel') }
  let(:queue_double) { double('queue', channel: channel) }
  let(:consumer_double) { double('consumer') }

  before do
    actor.instance_variable_set(:@queue, queue_double)
    actor.instance_variable_set(:@consumer, consumer_double)
    allow(actor).to receive(:lex_name).and_return('test_lex')
    allow(actor).to receive(:runner_name).and_return('test_runner')
    allow(actor).to receive(:log).and_return(double('log', warn: nil, info: nil, error: nil, debug: nil))
  end

  context 'when no consumer exists' do
    before { actor.instance_variable_set(:@consumer, nil) }

    it 'warns and returns without subscribing' do
      expect(queue_double).not_to receive(:subscribe_with)
      actor.activate
    end
  end

  context 'when the channel is open' do
    before { allow(channel).to receive(:open?).and_return(true) }

    it 'keeps an active prepared consumer and permits explicit activation after broker cancellation' do
      registry = { 'active' => consumer_double }
      actor.instance_variable_set(:@dedicated_channel, channel)
      allow(actor).to receive(:transport_lite_mode?).and_return(false)
      allow(consumer_double).to receive(:consumer_tag).and_return('active')
      allow(channel).to receive(:consumers).and_return(registry)
      expect(actor).not_to receive(:create_dedicated_channel)
      allow(queue_double).to receive(:subscribe_with)

      actor.prepare
      actor.activate
      expect(queue_double).not_to have_received(:subscribe_with)

      registry['active'] = double('recovered callback')
      actor.activate
      expect(queue_double).not_to have_received(:subscribe_with)

      registry.clear
      actor.activate
      expect(queue_double).to have_received(:subscribe_with).with(consumer_double).once
    end

    it 'rejects an unconfirmed generated binding before accepting a consumer' do
      exchange = double('exchange')
      allow(actor).to receive_messages(extension_dispatch_allowed?: true, default_exchange: double(new: exchange), amqp_prefix: 'lex.test')
      allow(queue_double).to receive(:with_binding_queue).and_yield(queue_double)
      expect(queue_double).to receive(:bind).with(exchange, routing_key: 'lex.test.runners.test_runner.#').and_return(false)
      expect { actor.send(:bind_runner_queue) }.to raise_error(IOError, /binding not confirmed/)
    end

    it 'refuses a new consumer on generated queues after their owner stops' do
      allow(actor).to receive(:transport_lite_mode?).and_return(false)
      allow(actor).to receive(:extension_dispatch_allowed?).and_return(false)
      expect(queue_double).not_to receive(:subscribe_with)
      expect { actor.activate }.to raise_error(IOError, /subscription owner/)
    end

    it 'refuses a new consumer if the owner stops while binding' do
      actor.instance_variable_set(:@subscription_bindings, [].freeze)
      allow(actor).to receive(:transport_lite_mode?).and_return(false)
      allow(actor).to receive(:transport_class).and_return(double('topology', bind_subscription: true))
      allow(actor).to receive(:extension_dispatch_allowed?).and_return(true, false)
      expect(queue_double).not_to receive(:subscribe_with)
      expect { actor.activate }.to raise_error(IOError, /subscription owner/)
    end

    it 'subscribes directly without re-preparing' do
      expect(actor).not_to receive(:prepare)
      expect(queue_double).to receive(:subscribe_with).with(consumer_double)
      actor.activate
    end
  end

  context 'when the channel is closed' do
    let(:fresh_channel) { double('fresh_channel') }
    let(:fresh_queue) { double('fresh_queue', channel: fresh_channel) }
    let(:fresh_consumer) { double('fresh_consumer') }

    before do
      allow(channel).to receive(:open?).and_return(false)
    end

    it 'calls prepare and retries subscribe on fresh channel' do
      allow(fresh_channel).to receive(:open?).and_return(true)
      allow(actor).to receive(:prepare) do
        actor.instance_variable_set(:@queue, fresh_queue)
        actor.instance_variable_set(:@consumer, fresh_consumer)
      end
      expect(fresh_queue).to receive(:subscribe_with).with(fresh_consumer)
      actor.activate
    end

    it 'logs and skips subscribe when re-prepare leaves channel closed' do
      allow(actor).to receive(:prepare) do
        actor.instance_variable_set(:@queue, fresh_queue)
        actor.instance_variable_set(:@consumer, fresh_consumer)
      end
      allow(fresh_channel).to receive(:open?).and_return(false)

      expect(fresh_queue).not_to receive(:subscribe_with)
      actor.activate
    end

    it 'logs and skips subscribe when re-prepare leaves no consumer' do
      allow(actor).to receive(:prepare) do
        actor.instance_variable_set(:@queue, fresh_queue)
        actor.instance_variable_set(:@consumer, nil)
      end
      allow(fresh_channel).to receive(:open?).and_return(true)

      expect(fresh_queue).not_to receive(:subscribe_with)
      actor.activate
    end
  end
end
