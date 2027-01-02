# frozen_string_literal: true

require 'spec_helper'
require 'legion/digital_worker'
require 'legion/digital_worker/lifecycle'
require 'legion/events'

RSpec.describe Legion::DigitalWorker, 'lifecycle event delivery' do
  it 'publishes a transition and an orphan notice through the real event bus after the update' do
    worker = double('Worker', worker_id: 'worker-42', lifecycle_state: 'active', owner_msid: 'owner',
                              retired_at: nil, retired_by: nil, retired_reason: nil, last_heartbeat_at: nil)
    history = []
    stub_const('Legion::Events', Legion::Events.dup)
    Legion::Events.clear
    Legion::Events.on('*') { |event| history << event }
    hide_const('Legion::Extensions::Governance')
    hide_const('Legion::Extensions::Extinction')
    hide_const('Legion::Audit')
    allow(described_class).to receive(:detect_orphans).and_return([worker])
    allow(worker).to receive(:update) { |values| history << values }

    expect(described_class.pause_orphans!).to eq([worker])
    expect(history).to match([
                               include(lifecycle_state: 'paused', consent_tier: 'consult'),
                               include(event: 'worker.lifecycle', worker_id: 'worker-42', from_state: 'active', to_state: 'paused'),
                               include(event: 'worker.orphan_detected', worker_id: 'worker-42', owner_msid: 'owner')
                             ])
  end
end
