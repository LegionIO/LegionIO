# frozen_string_literal: true

require 'spec_helper'
require 'sinatra/base'
require 'puma'
require 'legion/api/default_settings'
require 'legion/identity/middleware'

RSpec.describe Legion::Service do
  describe '#setup_api' do
    let(:service) { described_class.allocate }
    let(:api_defaults) { Legion::API::Settings.default }

    before do
      # Evaluate api_defaults before stub_const replaces Legion::API
      api_defaults
      stub_const('Legion::API', Class.new do
        def self.set(*); end

        def self.run!(**); end

        def self.running? = false
      end)
      allow(service).to receive(:require).and_return(true)
      allow(Legion::API).to receive(:use)
      allow(Legion::Settings).to receive(:[]).and_call_original
    end

    context 'when api.tls.enabled is false (default)' do
      before do
        allow(Legion::Settings).to receive(:[]).with(:api).and_return(
          api_defaults.merge(tls: { enabled: false })
        )
      end

      it 'does not configure ssl_bind on puma' do
        expect(Legion::API).to receive(:use).with(Legion::Identity::Middleware, require_auth: false, bind: api_defaults[:bind])
        expect(Legion::API).not_to receive(:set).with(:ssl_bind_options, anything)
        allow(Legion::API).to receive(:set)
        allow(Thread).to receive(:new).and_return(double(join: nil))
        service.send(:setup_api)
      end
    end

    context 'with a busy API port' do
      before do
        allow(Legion::Settings).to receive(:[]).with(:api).and_return(api_defaults.merge(bind_retries: 2, bind_retry_wait: 1))
        allow(Legion::Readiness).to receive(:mark_ready)
        allow(Legion::Readiness).to receive(:mark_not_ready)
        allow(Legion::Process).to receive(:quit_flag).and_return(nil)
        allow(service).to receive(:handle_exception)
        allow(service).to receive(:sleep)
        allow(Thread).to receive(:new) do |&job|
          @api_job = job
          double(join: nil, kill: nil)
        end
      end

      it 'distinguishes an intentional reload from an unexpected listener exit' do
        quit = Concurrent::AtomicBoolean.new(false)
        allow(Legion::Process).to receive(:quit_flag).and_return(quit)
        allow(service).to receive(:port_in_use?).and_return(false)
        service.setup_api
        old_listener = @api_job
        service.shutdown_api
        service.setup_api
        old_listener.call
        expect(quit.true?).to be(false)
        @api_job.call
        expect(quit.true?).to be(true)
      end

      it 'makes one initial attempt plus the configured retries without starting a listener' do
        allow(service).to receive(:port_in_use?).and_return(true)
        expect(Legion::API).not_to receive(:run!)
        service.setup_api
        @api_job.call
        expect(service).to have_received(:port_in_use?).exactly(3).times
        expect(service).to have_received(:sleep).with(1).twice
        expect(service).to have_received(:handle_exception).with(
          an_instance_of(Errno::EADDRINUSE), level: :error, operation: :api_bind, attempt: 3
        )
        expect(Legion::Readiness).to have_received(:mark_not_ready).with(:api)
      end

      it 'stops attempting to bind as soon as the server starts' do
        allow(service).to receive(:port_in_use?).and_return(true, false)
        expect(Legion::API).to receive(:run!).with(traps: false).once
        service.setup_api
        @api_job.call
        expect(service).to have_received(:port_in_use?).twice
        expect(service).to have_received(:sleep).once
        expect(Legion::Readiness).not_to have_received(:mark_not_ready)
      end
    end

    context 'when api.tls.enabled is true with cert and key' do
      let(:cert_path) { '/etc/ssl/server.crt' }
      let(:key_path)  { '/etc/ssl/server.key' }

      before do
        allow(Legion::Settings).to receive(:[]).with(:api).and_return(
          api_defaults.merge(
            tls: { enabled: true, cert: cert_path, key: key_path, ca: nil, verify: 'peer' }
          )
        )
      end

      it 'sets ssl_bind_options on the Legion::API Sinatra app' do
        ssl_opts = nil
        allow(Legion::API).to receive(:set) do |key, val|
          ssl_opts = val if key == :ssl_bind_options
        end
        allow(Thread).to receive(:new).and_return(double(join: nil))
        service.send(:setup_api)
        expect(ssl_opts).to include(cert: cert_path, key: key_path)
      end

      it 'sets server_settings to include ssl configuration' do
        server_settings = nil
        allow(Legion::API).to receive(:set) do |key, val|
          server_settings = val if key == :server_settings
        end
        allow(Thread).to receive(:new).and_return(double(join: nil))
        service.send(:setup_api)
        expect(server_settings).to be_a(Hash)
      end
    end

    context 'when api.tls.enabled is true but cert is missing' do
      before do
        allow(Legion::Settings).to receive(:[]).with(:api).and_return(
          api_defaults.merge(tls: { enabled: true, cert: nil, key: nil })
        )
        allow(Legion::Settings).to receive(:[]).with(:logging).and_return(nil)
        allow(Legion::Logging).to receive(:warn)
        allow(Legion::Logging).to receive(:error)
        allow(Legion::Logging).to receive(:emit_tagged) do |level, msg, **|
          Legion::Logging.public_send(level, msg) if Legion::Logging.respond_to?(level)
        end
      end

      it 'logs a warning and falls back to plain HTTP' do
        expect(Legion::Logging).to receive(:warn).with(match(/api.tls/i))
        allow(Thread).to receive(:new).and_return(double(join: nil))
        allow(Legion::API).to receive(:set)
        service.send(:setup_api)
      end
    end
  end
end
