# frozen_string_literal: true

require 'spec_helper'
require 'legion/service'
require 'legion/llm'
require 'legion/gaia/settings'

RSpec.describe Legion::Service do
  describe '#setup_settings' do
    let(:service) { described_class.allocate }

    before do
      service.instance_variable_set(:@gaia_requested, true)
      allow(service).to receive(:require).and_call_original
      # Keep the real load implementation and isolate this suite's loader.
      stub_const('Legion::Settings', Legion::Settings.clone)
      allow(Legion::Settings::Loader).to receive(:default_directories).and_return(
        ['/home/test/.legionio/settings', '/etc/legionio/settings']
      )
      stub_const('Legion::Readiness', Class.new do
        def self.mark_ready(*); end
      end)
      allow(Legion::Settings).to receive(:[])
      allow(Legion::Settings).to receive(:[]).with(:client).and_return(name: 'host')
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return({})
      allow(Legion::Settings).to receive(:set_prop)
      allow(Legion::Settings).to receive(:dig)
      allow(Legion::Settings).to receive(:register_library)
      loader = Legion::Settings::Loader.new
      loader.load_module_settings(extensions: Legion::Settings.get.merged_modules.fetch(:extensions))
      allow(Legion::Settings).to receive(:get).and_return(loader)
      allow(Legion::Logging).to receive(:info)
      allow(service.class).to receive(:log_privacy_mode_status)
    end

    it 'loads settings from existing canonical directories' do
      allow(Dir).to receive(:exist?).and_return(false)
      allow(Dir).to receive(:exist?).with('/etc/legionio/settings').and_return(true)

      expect(Legion::Settings).to receive(:load).with(config_dirs: ['/etc/legionio/settings'])
      service.send(:setup_settings)
    end

    it 'filters out non-existent directories' do
      allow(Dir).to receive(:exist?).and_return(false)

      expect(Legion::Settings).to receive(:load).with(config_dirs: [])
      service.send(:setup_settings)
    end

    it 'marks settings as ready' do
      allow(Dir).to receive(:exist?).and_return(false)
      allow(Legion::Settings).to receive(:load)

      expect(Legion::Identity::Resolver).to receive(:sync_mesh_client!).ordered.and_call_original
      expect(Legion::Settings).to receive(:register_library).with(:gaia, Legion::Gaia::Settings.default).ordered
      expect(Legion::Readiness).to receive(:mark_ready).with(:settings).ordered
      service.send(:setup_settings)
    end

    it 'loads selected owner defaults before operator settings and retains the post-load reset registration' do
      allow(Dir).to receive(:exist?).and_return(false)
      expect(service).to receive(:require).with('legion/gaia/settings').ordered.and_call_original
      expect(Legion::Settings).to receive(:load).with(config_dirs: []).ordered
      expect(Legion::Settings).to receive(:register_library).with(:gaia, Legion::Gaia::Settings.default).ordered

      service.setup_settings
    end

    it 'does not import or register an owner when selection is absent or false' do
      allow(Dir).to receive(:exist?).and_return(false)
      allow(Legion::Settings).to receive(:load)
      expect(service).not_to receive(:require).with('legion/gaia/settings')
      expect(Legion::Settings).not_to receive(:register_library).with(:gaia, anything)

      [nil, false].each do |selected|
        service.instance_variable_set(:@gaia_requested, selected)
        service.setup_settings
      end
    end

    it 'propagates a selected installed owner settings failure instead of marking settings ready' do
      error = LoadError.new('selected owner settings failed')
      allow(service).to receive(:require).with('legion/gaia/settings').and_raise(error)
      expect(Legion::Settings).not_to receive(:load)
      expect(Legion::Readiness).not_to receive(:mark_ready)

      expect { service.setup_settings }.to(raise_error { |raised| expect(raised).to equal(error) })
    end

    it 'leaves extension configuration to the owning gems on startup' do
      loader = Legion::Settings.get
      loader[:extensions][:agentic] = { learning: { write_to_apollo: false }, memory: { trace_store: :local } }
      loader[:privatecore] = { embedding_guard: { threshold: 0.1 } }
      loader[:extinction] = { enabled: false }
      loader[:agentic] = { learning: { write_to_apollo: true } }
      loader[:memory] = { trace_store: :shared }
      allow(Legion::Settings).to receive(:load).and_return(loader)
      allow(Legion::Settings).to receive(:[]) { |key| loader[key] }

      service.setup_settings
      expect(loader[:extensions].fetch(:agentic)).to eq(learning: { write_to_apollo: false }, memory: { trace_store: :local })
      expect(loader[:extensions]).not_to have_key(:privatecore)
      expect(loader[:extensions]).not_to have_key(:extinction)
      expect(loader[:extensions].fetch(:shutdown_timeout)).to eq(15)
    end

    it 'skips reload when settings are already loaded' do
      allow(Dir).to receive(:exist?).and_return(true)
      active = Legion::Settings::Loader.new
      Legion::Settings.loader = active
      allow(Legion::Settings).to receive(:get).and_call_original
      allow(active).to receive(:load_module_settings)
      Legion::Settings.instance_variable_set(:@loaded, true)

      expect(Legion::Settings::Loader).not_to receive(:new)
      expect(active).not_to receive(:load_directory)
      service.setup_settings
      expect(Legion::Settings.loader).to equal(active)
    end
  end

  describe 'routing settings on service reload' do
    let(:service) { described_class.allocate }
    let(:routing) { Legion::LLM::Routing::SettingsState }

    before do
      stub_const('Legion::LLM::Routing::SettingsState', Legion::LLM::Routing::SettingsState.clone)
      routing.reset!
      allow(Legion::Settings).to receive(:on_reload)
      allow(Legion::Readiness).to receive(:mark_ready)
      allow(service).to receive(:preload_llm_providers)
      allow(Legion::LLM).to receive(:start)
      service.instance_variable_set(:@reloading, true)
    end

    it 'updates new requests while leaving the previous generation unchanged' do
      original = routing.current
      before = original.input_framing_overhead_tokens
      Legion::Settings.with_overlay(llm: { router: { input_framing_overhead_tokens: before + 10 } }) do
        service.setup_llm
        expect(routing.current.input_framing_overhead_tokens).to eq(before + 10)
        expect(routing.current.generation).to eq(original.generation + 1)
        expect(original.input_framing_overhead_tokens).to eq(before)
      end
    end

    it 'keeps the ordinary reload callback when the first request arrives after a restart' do
      2.times { service.setup_llm }
      expect(Legion::Settings).to have_received(:on_reload).once
    end

    it 'does not start the replacement on a rejected snapshot' do
      allow(routing).to receive(:reload!).and_return(false)
      expect { service.setup_llm }.to raise_error(ArgumentError, /routing settings/)
      expect(Legion::LLM).not_to have_received(:start)
      expect(Legion::Readiness).not_to have_received(:mark_ready).with(:llm)
    end
  end

  describe 'logging level resolution' do
    let(:service) { described_class.allocate }

    before do
      allow(Legion::Logging).to receive(:setup)
    end

    it 'uses configured logging level when no CLI override is provided' do
      allow(Legion::Settings).to receive(:[]).with(:logging).and_return({ level: 'info' })

      expect(service.send(:bootstrap_log_level, nil)).to eq('info')
    end

    it 'uses CLI log level when one is provided' do
      allow(Legion::Settings).to receive(:[]).with(:logging).and_return({ level: 'info' })

      expect(service.send(:bootstrap_log_level, 'debug')).to eq('debug')
    end

    it 'reconfigures to the settings level when CLI override is nil' do
      allow(Legion::Settings).to receive(:[]).with(:logging).and_return(
        {
          level:       'info',
          format:      'text',
          log_file:    nil,
          log_stdout:  true,
          trace:       true,
          async:       true,
          include_pid: false
        }
      )

      expect(Legion::Logging).to receive(:setup).with(
        level:       'info',
        format:      :text,
        log_file:    nil,
        log_stdout:  true,
        trace:       true,
        async:       true,
        include_pid: false,
        color:       true
      )

      service.send(:reconfigure_logging, nil)
    end
  end
end
