# frozen_string_literal: true

require 'spec_helper'
require 'timeout'
require 'legion/audit/archiver_actor'

RSpec.describe Legion::Service, 'component lifecycle ownership' do
  let(:service) do
    described_class.allocate.tap do |instance|
      instance.instance_variable_set(:@lifecycle_mutex, Mutex.new)
      instance.instance_variable_set(:@api_enabled, false)
      instance.instance_variable_set(:@llm_enabled, true)
    end
  end

  around do |example|
    original_state = nil
    original_state = { loader: Legion::Settings.loader, readiness: Legion::Readiness.status.to_h }
    Legion::Settings.loader = Legion::Settings::Loader.new
    Legion::Settings.loader.settings[:llm] = { connected: true, api: {} }
    Legion::Settings.loader.settings[:extensions] = { shutdown_timeout: 2 }
    Legion::Settings.loader.settings[:crypt] = { mtls: { enabled: false } }
    Legion::Readiness.reset
    Legion::Readiness::COMPONENTS.each { |component| Legion::Readiness.mark_ready(component) }
    example.run
  ensure
    if original_state
      Legion::Settings.loader = original_state[:loader]
      Legion::Readiness.reset
      original_state[:readiness].each do |component, status|
        case status
        when true then Legion::Readiness.mark_ready(component)
        when :skipped then Legion::Readiness.mark_skipped(component)
        else Legion::Readiness.mark_not_ready(component)
        end
      end
    end
  end

  before do
    stub_const('Legion::LLM', Module.new)
    stub_const('Legion::LLM::Settings', Module.new)
    allow(Legion::LLM::Settings).to receive(:default).and_return(api: {})
    allow(Legion::LLM).to receive(:start) { Legion::Settings[:llm][:connected] = true }
    allow(Legion::LLM).to receive(:shutdown) do
      Legion::Settings[:llm][:connected] = false
      true
    end
    allow(service).to receive(:require).with('legion/llm').and_return(true)
    allow(service).to receive(:preload_llm_providers)
    allow(service).to receive(:shutdown_network_watchdog)
    allow(service).to receive(:shutdown_api)
    allow(service).to receive(:shutdown_apm)
    allow(service).to receive(:shutdown_mtls_rotation)
    allow(service).to receive(:setup_mtls_rotation)
    allow(service).to receive(:teardown_logging_transport)
    allow(service).to receive(:setup_logging_transport)
    allow(service).to receive(:setup_transport)
    allow(service).to receive(:setup_data)
    allow(service).to receive(:setup_cluster)
    allow(service).to receive(:setup_identity_before_llm)
    allow(service).to receive(:setup_identity)
    allow(service).to receive(:setup_dispatch)
    allow(service).to receive(:setup_supervision)
    allow(service).to receive(:load_extensions)
    allow(service).to receive(:register_core_tools)
    allow(service).to receive(:setup_network_watchdog)
    allow(service).to receive(:setup_mcp_prewarm)
    allow(service).to receive(:setup_audit_archiver)
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Settings).to receive(:load)
    allow(Legion::Settings).to receive(:resolve_secrets!)
    allow(Legion::Mode).to receive(:lite?).and_return(true)
    allow(Legion::Extensions).to receive(:shutdown).and_return(true)
    allow(Legion::Extensions).to receive(:flush_pending_registrations!)
    allow(Legion::Dispatch).to receive(:reset!)
    stub_const('Legion::Tools::Registry', Module.new)
    allow(Legion::Tools::Registry).to receive(:clear)
    hide_const('Legion::Tools::EmbeddingCache')
    %w[Gaia Apollo Rbac MCP].each { |name| hide_const("Legion::#{name}") }
    hide_const('Legion::Identity::Process')
    stub_const('Legion::Crypt', Module.new)
    allow(Legion::Crypt).to receive_messages(start: nil, shutdown: nil, cs: nil)
    stub_const('Legion::Cache', Module.new)
    allow(Legion::Cache).to receive_messages(setup: nil, shutdown: nil)
    stub_const('Legion::Data', Module.new)
    allow(Legion::Data).to receive_messages(shutdown: nil, connected?: false)
    stub_const('Legion::Transport::Connection', Module.new)
    allow(Legion::Transport::Connection).to receive_messages(shutdown: nil, session_open?: false)
  end

  it 'restores real LLM readiness before announcing a successful reload' do
    allow(Legion::LLM).to receive(:start) do
      expect(Legion::Readiness.ready?(:llm)).to be false
      Legion::Settings[:llm][:connected] = true
    end

    expect(service.reload).to be true
    expect(Legion::Readiness.ready?(:llm)).to be true
    expect(Legion::Readiness.ready?).to be true
    expect(Legion::Settings[:client][:ready]).to be true
    expect(Legion::Events).to have_received(:emit).with('service.ready').once
  end

  it 'retries an incomplete LLM drain after connected clears without closing its dependencies' do
    attempts = 0
    allow(Legion::LLM).to receive(:shutdown) do
      attempts += 1
      Legion::Settings[:llm][:connected] = false
      attempts > 1
    end

    expect(service.reload).to be false
    expect(Legion::Readiness.ready?(:llm)).to be false
    expect(Legion::Settings[:client][:ready]).to be false
    expect(Legion::Cache).not_to have_received(:shutdown)
    expect(Legion::Transport::Connection).not_to have_received(:shutdown)
    expect(Legion::LLM).not_to have_received(:start)
    expect(Legion::Events).not_to have_received(:emit).with('service.ready')

    expect(service.reload).to be true
    expect(Legion::LLM).to have_received(:shutdown).twice
    expect(Legion::LLM).to have_received(:start).once
    expect(Legion::Readiness.ready?(:llm)).to be true
  end

  it 'retains the same timed-out shutdown worker until it completes before reinitializing LLM' do
    entered = Concurrent::Event.new
    release = Concurrent::Event.new
    Legion::Settings[:extensions][:shutdown_timeout] = 0.02
    allow(Legion::LLM).to receive(:shutdown) do
      Legion::Settings[:llm][:connected] = false
      entered.set
      release.wait
      true
    end

    expect(service.reload).to be false
    expect(entered.wait(2)).to be true
    worker = service.instance_variable_get(:@llm_shutdown_thread)
    expect(service.reload).to be false
    expect(Legion::LLM).to have_received(:shutdown).once
    expect(Legion::Cache).not_to have_received(:shutdown)
    expect(Legion::Transport::Connection).not_to have_received(:shutdown)
    expect(Legion::LLM).not_to have_received(:start)
    expect(Legion::Events).not_to have_received(:emit).with('service.ready')

    release.set
    Legion::Settings[:extensions][:shutdown_timeout] = 2
    expect(service.reload).to be true
    expect(worker.alive?).to be false
    expect(Legion::LLM).to have_received(:shutdown).once
    expect(Legion::LLM).to have_received(:start).once
    expect(Legion::Readiness.ready?(:llm)).to be true
  ensure
    release&.set
    worker&.join(2)
  end

  it 'keeps one archiver after each successful reload and none when reloaded settings disable archival' do
    started = Queue.new
    reloads = 0
    Legion::Settings.loader.settings[:audit] = { retention: { enabled: true } }
    allow(service).to receive(:setup_audit_archiver).and_call_original
    allow_any_instance_of(Legion::Audit::ArchiverActor).to receive(:run_archival) { started << Thread.current }
    allow(Legion::Settings).to receive(:load) do |**|
      reloads += 1
      Legion::Settings[:audit][:retention][:enabled] = reloads < 3
    end

    expect(service.reload).to be true
    first = Timeout.timeout(2) { started.pop }
    expect(service.instance_variable_get(:@audit_archiver_thread)).to equal(first)
    expect(first).to be_alive

    expect(service.reload).to be true
    second = Timeout.timeout(2) { started.pop }
    expect(service.instance_variable_get(:@audit_archiver_thread)).to equal(second)
    expect(second).not_to equal(first)
    expect(first).not_to be_alive
    expect([first, second].count(&:alive?)).to eq(1)

    expect(service.reload).to be true
    expect(Legion::Audit::ArchiverActor.enabled?).to be false
    expect(second).not_to be_alive
    expect(service.instance_variable_get(:@audit_archiver_thread)).to be_nil
    expect(started).to be_empty
  ensure
    service.shutdown_audit_archiver(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 2)
  end

  [IOError, LoadError].each do |error_class|
    it "cleans up partial startup after #{error_class} even when connected never became true" do
      Legion::Settings[:llm][:connected] = false
      starts = 0
      allow(Legion::LLM).to receive(:start) do
        starts += 1
        raise error_class, 'partial LLM startup failed' if starts == 1

        Legion::Settings[:llm][:connected] = true
      end

      expect(service.setup_llm).to be false
      expect(Legion::Readiness.ready?(:llm)).to be false
      expect(Legion::Settings[:llm][:connected]).to be false
      expect(service.reload).to be true
      expect(Legion::LLM).to have_received(:shutdown).once
      expect(Legion::LLM).to have_received(:start).twice
      expect(Legion::Readiness.ready?(:llm)).to be true
    end
  end
end
