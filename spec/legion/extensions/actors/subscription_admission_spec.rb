# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Actors::Subscription, 'common delivery admission' do
  [true, false].each do |through_runner|
    it "checks the existing lifecycle control before use_runner=#{through_runner} dispatch" do
      actor = described_class.allocate
      target = Module.new { def self.check(**) = raise('must not execute') }
      queue = double('queue', acknowledge: true)
      actor.instance_variable_set(:@queue, queue)
      allow(actor).to receive_messages(process_message: { task_id: 555 }, find_function: :check, check_region_affinity: :local,
                                       use_runner?: through_runner, manual_ack: true, extension_dispatch_allowed?: false,
                                       lex_name: 'conditioner', runner_class: target)
      expect(target).not_to receive(:check)
      expect(Legion::Runner).not_to receive(:run)
      expect(Legion::Runner::Status).not_to receive(:update)
      expect(queue).to receive(:acknowledge).with(71).once
      Legion::Settings.with_overlay(client: { shutting_down: false }) do
        actor.send(:receive_delivery, delivery_info: double(delivery_tag: 71), metadata: {}, payload: '{}')
      end
    end
  end

  it 'keeps direct stage ownership when admitted without a Runner completion wrapper' do
    actor = described_class.allocate
    target = Module.new { def self.check(**) = { success: true } }
    queue = double('queue', acknowledge: true)
    actor.instance_variable_set(:@queue, queue)
    allow(actor).to receive_messages(process_message: { task_id: 555 }, find_function: :check, check_region_affinity: :local,
                                     use_runner?: false, manual_ack: true, extension_dispatch_allowed?: true,
                                     lex_name: 'conditioner', runner_class: target)
    expect(target).to receive(:check).with(task_id: 555).once.and_call_original
    expect(Legion::Runner).not_to receive(:run)
    expect(Legion::Runner::Status).not_to receive(:update)
    Legion::Settings.with_overlay(client: { shutting_down: false }) do
      actor.send(:receive_delivery, delivery_info: double(delivery_tag: 71), metadata: {}, payload: '{}')
    end
  end
end
