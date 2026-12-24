# frozen_string_literal: true

require 'spec_helper'
require 'legion/service'

RSpec.describe Legion::Service do
  let(:service) { described_class.allocate }
  let(:gaia) { Module.new }
  let(:config) do
    {
      gaia: { enabled: true, learning: { enabled: true }, shutdown: { heartbeat_wait_timeout: 1.0 } },
      data: { local: { enabled: true } }, client: {}
    }
  end

  before do
    service.instance_variable_set(:@gaia_requested, true)
    stub_const('Legion::Gaia', gaia)
    allow(service).to receive(:handle_exception)
    allow(Legion::Settings).to receive(:[]).and_call_original
    config.each { |key, section| allow(Legion::Settings).to receive(:[]).with(key).and_return(section) }
    allow(Legion::Settings).to receive(:merge_settings)
    allow(Legion::Readiness).to receive(:mark_ready)
    allow(Legion::Readiness).to receive(:mark_not_ready)
    allow(Legion::Readiness).to receive(:mark_skipped)
  end

  describe 'host-owned Mesh identity' do
    let(:loader) { Legion::Settings::Loader.new }

    before do
      allow(Legion::Settings).to receive(:[]) { |key| loader[key] }
      allow(Legion::Settings).to receive(:set_prop) { |key, value| loader[key] = value }
    end

    it 'binds the Mesh response identity to the host queue, including later provider changes' do
      loader[:client] = { name: 'host-node', ready: true }
      loader[:extensions][:mesh] = { client_name: 'untrusted', enabled: true }
      Legion::Identity::Resolver.sync_mesh_client!
      expect(loader[:extensions][:mesh]).to eq(client_name: 'host-node', enabled: true)

      provider = Object.new
      allow(Legion::Identity::Process).to receive(:bind!)
      allow(Legion::Identity::Process).to receive(:queue_prefix).and_return('agent.one.node', 'agent.two.node')
      %w[one two].each do |name|
        Legion::Identity::Resolver.send(:bind_process!, provider: provider, identity: { canonical_name: name })
        expect(loader[:client]).to eq(name: "agent.#{name}.node", ready: true)
        expect(loader[:extensions][:mesh]).to eq(client_name: loader[:client][:name], enabled: true)
      end
      expect(Legion::Identity::Process).to have_received(:bind!).twice
    end

    it 'clears an invalid Mesh override when the host has no peer address' do
      loader[:client] = { name: nil }
      loader[:extensions][:mesh] = { client_name: 'untrusted' }
      Legion::Identity::Resolver.sync_mesh_client!
      expect(loader[:extensions][:mesh][:client_name]).to be_nil
    end

    it 'leaves disabled Mesh alone' do
      loader[:extensions][:mesh] = false
      Legion::Identity::Resolver.sync_mesh_client!
      expect(loader[:extensions][:mesh]).to be(false)
    end
  end

  describe 'GAIA startup' do
    before do
      stub_const('Legion::Gaia::InvalidAgentError', Class.new(ArgumentError))
      allow(service).to receive(:require).with('legion/gaia').and_return(true)
      allow(gaia).to receive_messages(boot: nil, started?: true, router_mode?: false, status: { learning_ready: true })
    end

    it 'marks the requested learning capability ready only after a successful boot' do
      service.setup_gaia
      expect(gaia).to have_received(:boot)
      expect(Legion::Readiness).to have_received(:mark_ready).with(:gaia)
    end

    it 'does not report an interrupted or failed boot as ready' do
      allow(gaia).to receive(:started?).and_return(false)
      service.setup_gaia
      allow(gaia).to receive(:boot).and_raise(Legion::Gaia::InvalidAgentError, 'different agent')
      service.setup_gaia
      expect(Legion::Readiness).not_to have_received(:mark_ready)
      expect(Legion::Readiness).to have_received(:mark_not_ready).with(:gaia).twice
    end

    it 'lets programming errors propagate instead of treating them as invalid agent configuration' do
      [ArgumentError, NoMethodError, NotImplementedError, FrozenError, IndexError].each do |type|
        allow(gaia).to receive(:boot).and_raise(type, 'broken boot')
        expect { service.setup_gaia }.to raise_error(type)
      end
      expect(Legion::Readiness).not_to have_received(:mark_ready)
    end

    it 'distinguishes unavailable private storage from an intentionally non-learning role' do
      allow(gaia).to receive(:status).and_return(learning_ready: false)
      service.setup_gaia
      expect(Legion::Readiness).to have_received(:mark_not_ready).with(:gaia)
      config[:gaia][:learning][:enabled] = false
      service.setup_gaia
      expect(Legion::Readiness).to have_received(:mark_ready).with(:gaia)
      config[:gaia][:learning][:enabled] = true
      allow(gaia).to receive(:router_mode?).and_return(true)
      service.setup_gaia
      expect(Legion::Readiness).to have_received(:mark_ready).with(:gaia).twice
    end

    it 'reports invalid learning configuration as unavailable, without enabling learning or hiding a programming error' do
      [nil, false, { enabled: 'true' }].each do |invalid|
        config[:gaia][:learning] = invalid
        service.setup_gaia
      end
      expect(gaia).not_to have_received(:boot)
      expect(Legion::Readiness).to have_received(:mark_not_ready).with(:gaia).exactly(3).times
    end

    it 'respects explicit role and configuration opt-outs even with the gem loaded' do
      config[:gaia][:enabled] = false
      service.setup_gaia
      config[:gaia][:enabled] = true
      service.instance_variable_set(:@gaia_requested, false)
      service.setup_gaia
      expect(gaia).not_to have_received(:boot)
      expect(Legion::Readiness).to have_received(:mark_skipped).with(:gaia).twice
    end
  end

  describe 'cache fallback' do
    before do
      stub_const('Legion::Cache', Module.new)
      stub_const('Legion::Cache::Local', Module.new)
      allow(service).to receive(:require).with('legion/cache').and_return(true)
      allow(Legion::Cache).to receive(:setup).and_raise(IOError, 'cache unavailable')
    end

    it 'uses the local driver and marks it ready after a shared cache failure' do
      expect(Legion::Cache::Local).to receive(:setup).and_return(true)
      service.setup_cache
      expect(Legion::Readiness).to have_received(:mark_ready).with(:cache)
      expect(service).to have_received(:handle_exception).with(
        an_instance_of(Legion::Exception::PrivateError), level: :warn, operation: :setup_cache,
                                                        fallback: :cache_local, error_class: 'IOError'
      )
    end

    it 'does not mark an unavailable fallback ready' do
      allow(Legion::Cache::Local).to receive(:setup).and_return(false)
      service.setup_cache
      allow(Legion::Cache::Local).to receive(:setup).and_raise(IOError)
      service.setup_cache
      expect(Legion::Readiness).to have_received(:mark_not_ready).with(:cache).twice
      expect(Legion::Readiness).not_to have_received(:mark_ready)
    end

    it 'propagates setup defects without trying an alternate driver' do
      allow(Legion::Cache).to receive(:setup).and_raise(FrozenError)
      expect(Legion::Cache::Local).not_to receive(:setup)
      expect { service.setup_cache }.to raise_error(FrozenError)
    end
  end

  describe 'local fallback' do
    before do
      stub_const('Legion::Data', Module.new)
      stub_const('Legion::Data::Local', Module.new)
      stub_const('Legion::Data::Settings', Module.new)
      allow(Legion::Data::Settings).to receive(:default).and_return({})
      allow(service).to receive(:require).with('legion/data').and_return(true)
      allow(Legion::Data).to receive(:setup).and_raise(StandardError, 'missing shared catalog')
      allow(Legion::Data::Local).to receive_messages(connected?: false, setup: true)
    end

    it 'starts an enabled local store if shared setup failed before local migrations' do
      service.setup_data
      expect(Legion::Data::Local).to have_received(:setup).once
      expect(Legion::Readiness).to have_received(:mark_not_ready).with(:data)
      expect(Legion::Readiness).not_to have_received(:mark_ready).with(:data)
    end

    it 'marks shared storage ready when setup succeeds on a later attempt' do
      service.setup_data
      allow(Legion::Data).to receive(:setup).and_return(true)
      service.setup_data
      expect(Legion::Readiness).to have_received(:mark_ready).with(:data).once
      expect(Legion::Data::Local).to have_received(:setup).once
    end

    it 'does not convert a programming error into a local storage fallback' do
      [ArgumentError, FrozenError, IndexError].each do |type|
        allow(Legion::Data).to receive(:setup).and_raise(type, 'invalid call')
        expect { service.setup_data }.to raise_error(type, 'invalid call')
      end
      expect(Legion::Data::Local).not_to have_received(:setup)
    end

    it 'does not start storage on a malformed local configuration' do
      [nil, false, { enabled: 'true' }].each do |invalid|
        config[:data][:local] = invalid
        service.setup_data
      end
      expect(Legion::Data::Local).not_to have_received(:setup)
    end

    it 'respects an explicit storage opt-out' do
      config[:data][:local][:enabled] = false
      service.setup_data
      expect(Legion::Data::Local).not_to have_received(:setup)
    end
  end

  describe 'GAIA drain' do
    before do
      service.instance_variable_set(:@gaia_boot_attempted, true)
      allow(gaia).to receive(:started?).and_return(true)
      allow(gaia).to receive(:shutdown_pending?).and_return(false)
      allow(gaia).to receive(:shutdown_retryable?).and_return(false)
    end

    it 'joins the cooperative drain without injecting Timeout::Error into a final write' do
      allow(gaia).to receive(:started?).and_return(true, true, false)
      allow(gaia).to receive(:shutdown).and_return(stopped: false, quiescing: true)
      allow(gaia).to receive(:shutdown_pending?).and_return(true, false)
      expect(service).not_to receive(:shutdown_component)
      expect(service.drain_gaia).to be(true)
      expect(gaia).to have_received(:shutdown).once
      expect(Legion::Readiness).to have_received(:mark_not_ready).with(:gaia)
    end

    it 'bounds waiting without killing the worker or invoking shutdown twice' do
      stub_const('Legion::Readiness::DRAIN_TIMEOUT', 0)
      config[:gaia][:shutdown] = { heartbeat_wait_timeout: 0.1 }
      gate = Queue.new
      allow(gaia).to receive(:started?).and_return(true, true, false)
      allow(gaia).to receive(:shutdown) do
        gate.pop
        { stopped: true, quiescing: false }
      end
      expect(service.drain_gaia).to be(false)
      gate << :finished
      expect(service.drain_gaia).to be(true)
      expect(gaia).to have_received(:shutdown).once
    ensure
      gate << :finished
      service.instance_variable_get(:@gaia_drain)&.join(1)
    end

    it 'retains shared services on a failed final tracker write and lets the next caller retry it' do
      allow(Legion::Events).to receive(:emit)
      allow(service).to receive(:shutdown_network_watchdog)
      allow(service).to receive(:shutdown_api)
      allow(service).to receive(:shutdown_apm)
      allow(service).to receive(:drain_extensions).and_return(false)
      allow(gaia).to receive(:started?).and_return(true, true, false)
      incomplete = false
      allow(gaia).to receive(:shutdown_pending?) { incomplete }
      allow(gaia).to receive(:shutdown_retryable?) { incomplete }
      allow(gaia).to receive(:shutdown) do
        incomplete = !incomplete
        { stopped: !incomplete, quiescing: incomplete, retryable: incomplete }
      end
      expect(service).not_to receive(:sleep)
      expect(service).not_to receive(:shutdown_component)
      expect(service.reload).to eq(stopped: false, quiescing: true, component: :gaia)
      expect(service).not_to have_received(:drain_extensions)
      expect(service.reload).to eq(stopped: false, quiescing: true, component: :extensions)
      expect(gaia).to have_received(:shutdown).twice
    end

    it 'stops waiting when a deferred final write becomes retryable' do
      allow(gaia).to receive(:shutdown).and_return(stopped: false, quiescing: true)
      allow(gaia).to receive(:shutdown_pending?).and_return(true)
      allow(gaia).to receive(:shutdown_retryable?).and_return(false, true)
      allow(service).to receive(:sleep)
      expect(service.drain_gaia).to be(false)
      expect(service).to have_received(:sleep).once
      expect(gaia).to have_received(:shutdown).once
    end

    %i[shutdown reload].each do |operation|
      it "does not close the store or restart services during #{operation} while GAIA owns it" do
        allow(Legion::Events).to receive(:emit)
        allow(service).to receive(:sleep)
        allow(service).to receive(:shutdown_network_watchdog)
        allow(service).to receive(:shutdown_api)
        allow(service).to receive(:shutdown_apm)
        allow(service).to receive(:shutdown_audit_archiver)
        allow(gaia).to receive_messages(started?: false, shutdown_pending?: true)
        expect(gaia).not_to receive(:shutdown)
        expect(service).not_to receive(:shutdown_component)
        expect(service.public_send(operation)).to eq(stopped: false, quiescing: true, component: :gaia)
      end
    end
  end
end
