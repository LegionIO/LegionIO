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

  describe 'legacy extension settings' do
    let(:loader) { Legion::Settings::Loader.new }
    let(:legacy) do
      {
        snapshot: { enabled: true, auto_save_on_shutdown: true, auto_restore_on_boot: false, directory: '/local', unused: 'ignore' },
        memory: { trace_store: :shared, pre_compact: { enabled: false, unused: 'ignore' } },
        agent: { id: 'agent-one' }, data: { tenant_id: 'tenant-one' },
        gaia: { enabled: true, agent_id: 'agent-two', learning: { enabled: false, unused: 'ignore' } },
        agentic: { learning: { write_to_apollo: true, min_lesson_severity: 0.9, unused: 'ignore' } },
        extinction: { enabled: false, governance_required: false, stale_threshold_hours: 8, monitor_interval: 4,
                      archive_on_escalate: false, max_history: 40, unused: 'ignore' },
        privatecore: { embedding_guard: { threshold: 0.4, unused: 'ignore' }, unused: 'ignore' }
      }
    end

    before do
      legacy.each { |key, value| loader[key] = value }
      allow(Legion::Settings).to receive(:[]) { |key| loader[key] }
      allow(Legion::Settings).to receive(:set_prop) { |key, value| loader[key] = value }
    end

    it 'imports only the historical settings and preserves explicit restrictions and arrays' do
      loader[:extensions][:agentic].merge!(
        blocked:  %w[blocked],
        memory:   { snapshot: { enabled: false }, gaia: { agent_id: 'agent-three' } },
        learning: { write_to_apollo: false }
      )
      service.migrate_extension_settings!
      migrated = loader[:extensions][:agentic]
      expect(migrated[:blocked]).to eq(%w[blocked])
      expect(migrated[:memory]).to eq(
        snapshot: { enabled: false, auto_save_on_shutdown: true, auto_restore_on_boot: false, directory: '/local' },
        trace_store: :shared, pre_compact: { enabled: false }, agent_id: 'agent-one', tenant_id: 'tenant-one',
        gaia: { enabled: true, agent_id: 'agent-three', learning: { enabled: false } }
      )
      expect(migrated[:learning]).to eq(write_to_apollo: false, min_lesson_severity: 0.9)
      expect(loader[:snapshot][:enabled]).to be(true)
      expect(loader.merged_modules).not_to have_key(:extensions)
    end

    it 'binds the Mesh response identity to the host queue, including later provider changes' do
      loader[:client] = { name: 'host-node', ready: true }
      loader[:extensions][:mesh] = { client_name: 'untrusted', enabled: true }
      service.migrate_extension_settings!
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
      service.migrate_extension_settings!
      expect(loader[:extensions][:mesh][:client_name]).to be_nil
    end

    it 'does not propagate malformed optional sections into extension configuration' do
      loader[:snapshot] = 'invalid'
      loader[:memory] = { pre_compact: [], trace_store: 5 }
      loader[:gaia] = []
      loader[:agentic] = { learning: :invalid }
      loader[:privatecore] = { embedding_guard: { threshold: 'invalid' } }
      loader[:extinction] = :invalid
      loader[:extensions][:mesh] = false

      service.migrate_extension_settings!
      expect(loader[:extensions][:agentic][:memory]).to eq(agent_id: 'agent-one', tenant_id: 'tenant-one')
      expect(loader[:extensions][:agentic]).not_to have_key(:learning)
      expect(loader[:extensions]).not_to have_key(:extinction)
      expect(loader[:extensions]).not_to have_key(:privatecore)
      expect(loader[:extensions][:mesh]).to be(false)
    end

    it 'imports historical Extinction settings without seeding PrivateCore from the top level' do
      service.migrate_extension_settings!
      expect(loader[:extensions][:extinction]).to eq(legacy[:extinction].except(:unused))
      expect(loader[:extensions]).not_to have_key(:privatecore)
      expect(loader[:privatecore][:embedding_guard][:threshold]).to eq(0.4)
    end

    it 'keeps explicit extension settings when both locations are present' do
      loader[:extensions][:extinction] = { enabled: true, max_history: 0 }
      loader[:extensions][:privatecore] = { embedding_guard: { threshold: 0.0 } }
      service.migrate_extension_settings!
      expect(loader[:extensions][:extinction]).to include(enabled: true, max_history: 0, governance_required: false)
      expect(loader[:extensions][:privatecore]).to eq(embedding_guard: { threshold: 0.0 })
      expect(loader[:extinction][:enabled]).to be(false)
      expect(loader[:privatecore][:embedding_guard][:threshold]).to eq(0.4)
    end

    it 'carries a legacy opt-out without overriding a newly configured value on a later load' do
      loader[:agentic][:learning][:write_to_apollo] = false
      service.migrate_extension_settings!
      expect(loader[:extensions].dig(:agentic, :learning, :write_to_apollo)).to be(false)
      loader[:extensions] = { agentic: { learning: { write_to_apollo: true } } }
      service.migrate_extension_settings!
      expect(loader[:extensions].dig(:agentic, :learning, :write_to_apollo)).to be(true)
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
      allow(gaia).to receive(:settings) { config[:gaia] }
      allow(gaia).to receive(:started?).and_return(true)
      allow(gaia).to receive(:shutdown_pending?).and_return(false)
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
