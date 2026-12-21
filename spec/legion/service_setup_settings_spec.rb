# frozen_string_literal: true

require 'spec_helper'
require 'legion/service'

RSpec.describe Legion::Service do
  describe '#setup_settings' do
    let(:service) { described_class.allocate }

    before do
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
      allow(Legion::Settings).to receive(:get).and_return(Legion::Settings::Loader.new)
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

      expect(Legion::Settings.get).to receive(:load_module_settings).with(extensions: { shutdown_timeout: 15 }).ordered.and_call_original
      expect(Legion::Identity::Resolver).to receive(:sync_mesh_client!).ordered.and_call_original
      expect(Legion::Settings).to receive(:register_library).with(:gaia, Legion::Gaia::Settings.default).ordered
      expect(Legion::Readiness).to receive(:mark_ready).with(:settings).ordered
      service.send(:setup_settings)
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
      active = instance_double(Legion::Settings::Loader)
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
