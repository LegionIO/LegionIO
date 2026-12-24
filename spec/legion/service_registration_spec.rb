# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Service, 'runner registration' do
  subject(:service) { described_class.allocate }

  before do
    %i[setup_logging bootstrap_log_level setup_settings apply_cli_overrides setup_compliance setup_local_mode reconfigure_logging
       setup_transport setup_logging_transport setup_dispatch setup_identity_before_llm setup_apollo setup_gaia setup_telemetry
       setup_audit_archiver setup_safety_metrics load_extensions setup_generated_functions setup_identity register_credential_providers
       rediscover_gaia setup_memory_tracing].each { |name| allow(service).to receive(name) }
    allow(service).to receive(:require).with('legion/api/default_settings')
    allow(service).to receive(:personal_gaia_listener?).and_return(false)
    allow(service).to receive(:register_core_tools) { throw :registered }
    allow(Legion::Settings).to receive(:resolve_secrets!)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:client).and_return(name: 'test')
    allow(Legion::Settings).to receive(:[]).with(:data).and_return(connected: false)
    allow(Legion::Readiness).to receive(:mark_ready)
    allow(Legion::Readiness).to receive(:mark_not_ready)
    allow(Legion::Readiness).to receive(:mark_skipped)
    allow(Legion::Extensions).to receive(:flush_pending_registrations!)
  end

  def boot(transport: true, extensions: true, role: :router, **)
    catch(:registered) do
      service.send(:initialize, role: role, cache: false, crypt: false, transport: transport, extensions: extensions, **)
    end
  end

  it 'flushes once after discovery and credential setup on a fresh boot without a database' do
    expect(service).to receive(:load_extensions).ordered
    expect(service).to receive(:setup_identity).ordered
    expect(service).to receive(:register_credential_providers).ordered
    expect(Legion::Extensions).to receive(:flush_pending_registrations!).with(transport: true).once.ordered
    expect(Legion::Readiness).to receive(:mark_ready).with(:extensions).ordered
    boot
  end

  it 'allows local registration without publishing when only the database is connected' do
    allow(Legion::Settings).to receive(:[]).with(:data).and_return(connected: true)
    boot(transport: false)
    expect(service).to have_received(:register_credential_providers)
    expect(Legion::Extensions).to have_received(:flush_pending_registrations!).with(transport: false)
  end

  it 'does not declare readiness if local registration raises' do
    allow(Legion::Extensions).to receive(:flush_pending_registrations!).and_raise('Local extension registration failed')
    expect { boot }.to raise_error(RuntimeError, 'Local extension registration failed')
    expect(Legion::Readiness).to have_received(:mark_not_ready).with(:extensions)
    expect(Legion::Readiness).not_to have_received(:mark_ready).with(:extensions)
  end

  it 'keeps optional transport-only roles available if the remote consumer is absent' do
    allow(Legion::Extensions).to receive(:flush_pending_registrations!).and_return(false)
    boot
    expect(Legion::Readiness).to have_received(:mark_ready).with(:extensions)
  end

  it 'does not publish when extension loading is disabled' do
    boot(extensions: false)
    expect(Legion::Extensions).not_to have_received(:flush_pending_registrations!)
  end

  it 'withholds readiness until the replacement settings have loaded' do
    allow(Legion::Identity::Resolver).to receive(:sync_mesh_client!)
    expect(Legion::Readiness).to receive(:mark_not_ready).with(:settings).ordered
    expect(Legion::Settings).to receive(:load).with(force: true, config_dirs: an_instance_of(Array)).ordered
    expect(Legion::Readiness).to receive(:mark_ready).with(:settings).ordered
    service.send(:reload_settings)
  end

  context 'on reload' do
    before do
      %i[prepare_memory_checkpoint shutdown_network_watchdog shutdown_api shutdown_apm shutdown_component teardown_logging_transport
         reload_settings fetch_phase5_bootstrap_creds setup_cache setup_data setup_rbac setup_cluster setup_supervision].each do |name|
        allow(service).to receive(name)
      end
      allow(service).to receive_messages(drain_gaia: true, drain_extensions: true)
      allow(Legion::Readiness).to receive(:wait_until_not_ready)
      allow(Legion::TaskOutcomeObserver).to receive(:shutdown)
      allow(Legion::Tools::Registry).to receive(:clear)
      allow(Legion::Tools::EmbeddingCache).to receive(:clear_memory)
      allow(Legion::Dispatch).to receive(:resume!)
      stub_const('Legion::Crypt', Module.new { def self.start; end })
      stub_const('Legion::Identity::Process', Module.new { def self.refresh_credentials; end })
      allow(Legion::Transport::Connection).to receive(:session_open?).and_return(true)
    end

    [{ role: :router }, { role: :worker, data: false, llm: false }].each do |options|
      it "keeps Data disabled on the #{options[:role]} across repeated reloads while registration continues" do
        stub_const('Legion::Rbac', Module.new)
        boot(**options)
        2.times { catch(:registered) { service.reload } }

        expect(service).not_to have_received(:shutdown_component).with(name: 'Data')
        expect(service).not_to have_received(:setup_data)
        expect(service).not_to have_received(:setup_rbac)
        expect(Legion::Readiness).not_to have_received(:mark_ready).with(:data)
        expect(Legion::Readiness).to have_received(:mark_skipped).with(:data).exactly(3).times
        expect(Legion::Extensions).to have_received(:flush_pending_registrations!).with(transport: true).exactly(3).times
      end
    end

    [{ role: :worker, llm: false }, { role: :router, data: true }].each do |options|
      it "retries requested Data on the #{options[:role]} even when the previous connection was unavailable" do
        stub_const('Legion::Rbac', Module.new)
        boot(**options)
        2.times { catch(:registered) { service.reload } }

        expect(service).to have_received(:shutdown_component).with(name: 'Data').twice
        expect(service).to have_received(:setup_data).exactly(3).times
        expect(service).to have_received(:setup_rbac).exactly(3).times
        expect(Legion::Extensions).to have_received(:flush_pending_registrations!).with(transport: true).exactly(3).times
      end
    end

    it 'flushes once after refreshed credentials and extension loading' do
      expect(service).to receive(:load_extensions).ordered
      expect(service).to receive(:register_credential_providers).ordered
      expect(Legion::Extensions).to receive(:flush_pending_registrations!).with(transport: true).once.ordered
      expect(Legion::Readiness).to receive(:mark_ready).with(:extensions).ordered
      catch(:registered) { service.send(:reload_services) }
    end

    it 'skips publication while the transport session is unavailable' do
      allow(Legion::Transport::Connection).to receive(:session_open?).and_return(false)
      catch(:registered) { service.send(:reload_services) }
      expect(Legion::Extensions).not_to have_received(:flush_pending_registrations!)
    end
  end
end
