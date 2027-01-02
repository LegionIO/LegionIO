# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/in_process'

RSpec.describe Legion::Extensions::Actors::Subscription, '#subscribe' do
  describe 'after the business function has returned' do
    let(:actor) { described_class.allocate }
    let(:queue) { double('queue', reject: true, acknowledge: true) }
    let(:receiver) { stub_const('TestRunners::Receipt', Module.new { def self.record(**) = { done: true } }) }
    let(:update) { double('TaskUpdate', publish!: { accepted: true, status: :accepted }) }
    let(:check) { double('CheckSubtask', publish!: { accepted: true, status: :accepted }) }
    let(:rejection) { Legion::Transport::PublishRejected.new(result: { accepted: false, status: :unroutable }) }

    before do
      actor.instance_variable_set(:@queue, queue)
      allow(actor).to receive_messages(lex_name: 'demo', runner_class: receiver, find_function: :record, manual_ack: true,
                                       use_runner?: true, check_subtask?: true, generate_task?: false, process_message: { task_id: 711, args: {} })
      allow(actor).to receive(:handle_exception)
      allow(actor).to receive(:reject_or_retry)
      allow(receiver).to receive(:record).and_call_original
      allow(Legion::Transport::Messages::TaskUpdate).to receive(:new).and_return(update)
      allow(Legion::Transport::Messages::CheckSubtask).to receive(:new).and_return(check)
    end

    def deliver
      Legion::Settings.with_overlay(data: { connected: false }, transport: { task_update_attempts: 2 }) do
        actor.send(:receive_delivery, delivery_info: double(delivery_tag: 13), metadata: double(headers: {}), payload: '{}')
      end
    end

    %i[update check].each do |stage|
      it "tries only the #{stage} again when the route is missing" do
        expect(public_send(stage)).to receive(:publish!).twice.and_raise(rejection)
        deliver
        expect(receiver).to have_received(:record).once
        expect(check).not_to have_received(:publish!) if stage == :update
        expect(update).to have_received(:publish!).once if stage == :check
        expect(actor).to have_received(:handle_exception).with(rejection, hash_including(operation: :deliver_task_outcome))
        expect(actor).not_to have_received(:reject_or_retry)
        expect(queue).to have_received(:reject).with(13, requeue: false).once
        expect(queue).not_to have_received(:acknowledge)
      end
    end

    it 'acknowledges the original once if the check can be delivered on retry' do
      attempts = 0
      allow(check).to receive(:publish!) do
        attempts += 1
        raise rejection if attempts == 1

        { accepted: true, status: :accepted }
      end
      deliver
      expect(receiver).to have_received(:record).once
      expect(update).to have_received(:publish!).once
      expect(check).to have_received(:publish!).twice
      expect(actor).not_to have_received(:reject_or_retry)
      expect(queue).to have_received(:acknowledge).with(13).once
    end

    it 'keeps the normal subscription retries for a function that raises' do
      allow(receiver).to receive(:record).and_raise(IOError, 'temporary failure')
      allow(actor).to receive(:reject_or_retry).and_return(:retried)
      deliver
      expect(actor).to have_received(:reject_or_retry).with(anything, anything, '{}', task_id: 711).once
      expect(queue).not_to have_received(:reject)
      expect(check).not_to have_received(:publish!)
      expect(update).not_to have_received(:publish!)
    end

    it 'reports exactly one failure if the broker cannot take another attempt' do
      allow(receiver).to receive(:record).and_raise(IOError, 'failed again')
      allow(actor).to receive(:reject_or_retry).and_call_original
      allow(actor).to receive(:sleep)
      allow(actor).to receive(:republish_with_retry_count).and_return(false)
      deliver
      expect(update).to have_received(:publish!).once
      expect(check).not_to have_received(:publish!)
      expect(queue).to have_received(:reject).with(13, requeue: false).once
    end

    it 'keeps the same generated task ID and the original message identity on retry' do
      exchange = double('retry exchange')
      allow(actor).to receive(:transport_channel).and_return(double(default_exchange: exchange))
      allow(queue).to receive(:name).and_return('demo')
      headers = { 'extra' => 3 }
      meta = double(headers: headers, content_type: 'application/json', content_encoding: nil, message_id: 'original', correlation_id: 'job', reply_to: nil)
      expect(Legion::Transport::Publisher).to receive(:publish!).with(
        exchange: exchange, payload: '{}',
        envelope: hash_including(message_id: 'original', correlation_id: 'job', mandatory: true,
                                 headers: { 'extra' => 3, 'task_id' => 711, 'x-retry-count' => 1 })
      )
      actor.send(:republish_with_retry_count, {}, meta, '{}', 1, task_id: 711)
      expect(headers).to eq('extra' => 3)
    end

    it 'rejects the original when Lite has no route for its retry' do
      channel = Legion::Transport::InProcess::Channel.new
      allow(actor).to receive(:transport_channel).and_return(channel)
      allow(actor).to receive(:reject_or_retry).and_call_original
      allow(actor).to receive(:sleep)
      allow(queue).to receive(:name).and_return("unbound-#{SecureRandom.uuid}")
      meta = double(headers: {}, content_type: 'application/json', content_encoding: nil, message_id: 'first', correlation_id: nil, reply_to: nil)
      Legion::Settings.with_overlay(transport: Legion::Transport::Settings.default) do
        actor.send(:reject_or_retry, double(delivery_tag: 17), meta, '{}')
      end
      expect(queue).not_to have_received(:acknowledge)
      expect(queue).to have_received(:reject).with(17, requeue: false).once
    ensure
      channel&.close
    end

    it 'does not retry a direct call after the operation returned and acknowledgement failed' do
      allow(actor).to receive(:use_runner?).and_return(false)
      allow(queue).to receive(:acknowledge).and_raise(IOError, 'broker unavailable')
      deliver
      expect(receiver).to have_received(:record).once
      expect(actor).not_to have_received(:reject_or_retry)
      expect(queue).to have_received(:reject).with(13, requeue: false).once
    end

    it 'rejects a programming mistake once, preserving its exception and leaving no queued retry' do
      allow(receiver).to receive(:record).and_raise(ArgumentError, 'invalid arguments')
      expect { deliver }.to raise_error(ArgumentError, 'invalid arguments')
      expect(receiver).to have_received(:record).once
      expect(update).to have_received(:publish!).once
      expect(queue).to have_received(:reject).with(13, requeue: false).once
      expect(actor).not_to have_received(:reject_or_retry)
    end

    it 'does not reject or requeue an acknowledged delivery if cleanup fails' do
      allow(actor).to receive(:cancel).and_raise(IOError, 'close failed')
      Legion::Settings.with_overlay(client: { shutting_down: true }) { deliver }
      expect(actor).to have_received(:cancel).once
      expect(queue).to have_received(:acknowledge).once
      expect(queue).not_to have_received(:reject)
      expect(actor).not_to have_received(:reject_or_retry)
    end

    it 'settles once if the retry cannot acquire a publisher channel' do
      allow(actor).to receive(:reject_or_retry).and_call_original
      allow(actor).to receive(:sleep)
      allow(actor).to receive(:transport_channel).and_raise(Legion::Transport::PoolTimeout)
      allow(queue).to receive(:name).and_return('offline')
      allow(receiver).to receive(:record).and_raise(IOError, 'temporary')
      meta = double(headers: {}, content_type: 'application/json', content_encoding: nil, message_id: 'first', correlation_id: nil, reply_to: nil)
      Legion::Settings.with_overlay(data: { connected: false }, transport: Legion::Service::Settings.transport) do
        actor.send(:receive_delivery, delivery_info: double(delivery_tag: 19), metadata: meta, payload: '{}')
      end
      expect(queue).to have_received(:reject).with(19, requeue: false).once
      expect(update).to have_received(:publish!).once
    end
  end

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

  it 'returns an unstarted manual delivery through the normal shutdown drain' do
    session = Legion::Transport::InProcess::Session.new.start
    owner = session.create_channel
    replacement = session.create_channel
    queue = Legion::Transport::InProcess::Queue.new(owner, "quiescing-#{SecureRandom.uuid}")
    next_queue = Legion::Transport::InProcess::Queue.new(replacement, queue.name)
    exchange = owner.exchange("source-#{SecureRandom.uuid}")
    queue.bind(exchange, routing_key: 'test.report')
    actor = described_class.allocate
    actor.instance_variable_set(:@queue, queue)
    allow(actor).to receive_messages(lex_name: 'demo', runner_name: 'report', runner_class: 'Demo', find_function: :report)
    allow(actor).to receive(:extension_dispatch_allowed?).and_return(false)
    expect(actor).not_to receive(:reject_or_retry)
    expect(queue).not_to receive(:reject)
    expect(queue).not_to receive(:acknowledge)
    expect(Legion::Runner).not_to receive(:run)
    actor.subscribe
    received = []
    next_queue.subscribe(manual_ack: true) do |info, metadata, body|
      received << [info.redelivered, metadata.message_id, body]
      next_queue.acknowledge(info.delivery_tag)
    end

    original = Legion::JSON.dump({ task_id: 711, function: 'report' })
    Legion::Settings.with_overlay(client: { shutting_down: true }) do
      exchange.publish(original, routing_key: 'test.report', content_type: 'application/json', message_id: 'original')
    end
    expect(received).to be_empty
    expect(owner).to be_open
    expect(actor.wait_for_callbacks(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 1)).to be(true)
    expect(owner).not_to be_open
    expect(received).to eq([[true, 'original', original]])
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
