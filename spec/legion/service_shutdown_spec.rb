# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe Legion::Service do
  let(:service) { described_class.allocate }

  it 'accepts the existing positional component name and invokes the callback once' do
    calls = []
    expect(service.shutdown_component('fixture') { calls << :done }).to eq([:done])
    expect(calls).to eq([:done])
  end

  before do
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:warn)
    allow(Legion::Logging).to receive(:error)
    allow(Legion::Logging).to receive(:debug)
    allow(Legion::Logging).to receive(:emit_tagged) do |level, msg, **|
      Legion::Logging.public_send(level, msg) if Legion::Logging.respond_to?(level)
    end
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:client).and_return({ ready: true, shutting_down: false })
    allow(Legion::Settings).to receive(:[]).with(:data).and_return({ connected: false })
    allow(Legion::Settings).to receive(:[]).with(:cache).and_return({ connected: false })
    allow(Legion::Settings).to receive(:[]).with(:transport).and_return({ connected: false })
    allow(Legion::Settings).to receive(:[]).with(:llm).and_return(nil)
    allow(Legion::Settings).to receive(:[]).with(:rbac).and_return(nil)
    allow(Legion::Settings).to receive(:[]).with(:network).and_return(nil)
    allow(Legion::Settings).to receive(:dig).and_return(nil)
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(Legion::Service::Settings.extensions)
  end

  describe '#shutdown_component' do
    it 'executes the block normally when it completes in time' do
      executed = false
      service.shutdown_component(name: 'Test') { executed = true }
      expect(executed).to be true
    end

    it 'does not raise when the block times out' do
      expect do
        service.shutdown_component(name: 'Test', timeout: 0.1) { sleep 5 }
      end.not_to raise_error
    end

    it 'logs a warning when the block times out' do
      allow(Legion::Logging).to receive(:async_producer?).and_return(false)
      allow(service).to receive(:handle_exception).and_call_original
      # Distinguish this warning from other examples' asynchronously delivered timeout logs.
      service.shutdown_component(name: 'TimeoutProbe', timeout: 0.1) { sleep 5 }
      expect(service).to have_received(:handle_exception).with(
        an_instance_of(Legion::Exception::PrivateError), level: :warn, operation: 'service.shutdown_component',
                                                        component: 'TimeoutProbe', timeout: 0.1, error_class: 'Timeout::Error'
      )
      expect(Legion::Logging).to have_received(:warn).with(/TimeoutProbe shutdown timed out after 0\.1s/)
    end

    it 'completes within the timeout even if the block hangs' do
      start = Time.now
      service.shutdown_component(name: 'Test', timeout: 0.5) { sleep 60 }
      elapsed = Time.now - start
      expect(elapsed).to be < 2.0
    end

    it 'propagates programming errors from a shutdown hook' do
      [ArgumentError, IndexError, NoMethodError, FrozenError, NotImplementedError].each do |error|
        expect { service.shutdown_component(name: 'Test') { raise error, 'faulty hook' } }.to raise_error(error)
      end
    end

    it 'rescues StandardError from the block' do
      expect do
        service.shutdown_component(name: 'Test') { raise 'boom' }
      end.not_to raise_error
    end

    it 'logs a warning on StandardError' do
      allow(service).to receive(:handle_exception)
      service.shutdown_component(name: 'Test') { raise 'boom' }
      expect(service).to have_received(:handle_exception).with(
        instance_of(Legion::Exception::PrivateError),
        level:       :warn,
        operation:   'service.shutdown_component',
        component:   'Test',
        timeout:     5,
        error_class: 'RuntimeError'
      )
    end
  end

  describe '#shutdown' do
    before do
      allow(service).to receive(:shutdown_network_watchdog)
      allow(service).to receive(:shutdown_audit_archiver)
      allow(service).to receive(:shutdown_api)
      allow(service).to receive(:shutdown_mtls_rotation)
      allow(Legion::Readiness).to receive(:mark_not_ready)

      # Stub identity broker shutdown to avoid leaked-double errors
      broker_mod = Module.new
      stub_const('Legion::Identity::Broker', broker_mod)
      allow(broker_mod).to receive(:shutdown)

      # Stub extensions shutdown
      allow(Legion::Extensions).to receive(:shutdown)

      # Stub cache shutdown
      cache_mod = Module.new
      stub_const('Legion::Cache', cache_mod)
      allow(cache_mod).to receive(:shutdown)

      # Stub transport shutdown
      transport_conn = Module.new
      stub_const('Legion::Transport::Connection', transport_conn)
      allow(transport_conn).to receive(:shutdown)

      # Stub crypt shutdown
      crypt_mod = Module.new
      stub_const('Legion::Crypt', crypt_mod)
      allow(crypt_mod).to receive(:shutdown)
      stub_const('Legion::Crypt::JwksClient', Module.new)
      allow(Legion::Crypt::JwksClient).to receive(:stop_background_refresh!)
    end

    it 'applies the configured extension timeout and shuts down JWKS refresh' do
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(shutdown_timeout: 4)
      earliest = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 4
      service.shutdown
      latest = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 4
      expect(Legion::Extensions).to have_received(:shutdown).with(deadline: a_value_between(earliest, latest), initiator: Thread.current,
                                                                  reopen_dispatch: false)
      expect(Legion::Crypt::JwksClient).to have_received(:stop_background_refresh!).once
    end

    describe 'the optional Memory checkpoint' do
      let(:snapshot) { Module.new }

      before do
        stub_const('Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot', snapshot)
        allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:bind_maintenance!)
      end

      it 'keeps the ordinary event and shutdown path when the Memory plugin is not loaded' do
        hide_const('Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot')
        expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:bind_maintenance!)
        expect(snapshot).not_to receive(:prepare_checkpoint)
        service.shutdown
        expect(Legion::Events).to have_received(:emit).with('service.shutting_down')
        expect(Legion::Cache).to have_received(:shutdown).once
      end

      it 'does not wait for an unbound or disabled plugin' do
        expect(snapshot).to receive(:prepare_checkpoint).with(boot: nil).and_return(false)
        expect(snapshot).not_to receive(:checkpoint_after_drain)
        service.shutdown
        expect(Legion::Events).to have_received(:emit).with('service.shutting_down')
        expect(Legion::Cache).to have_received(:shutdown).once
      end

      it 'waits for both sets of writers, then saves once before storage closes' do
        expect(snapshot).to receive(:prepare_checkpoint).ordered.and_return(true)
        expect(Legion::Events).to receive(:emit).with('service.shutting_down', checkpoint_deferred: true).ordered
        expect(service).to receive(:drain_gaia).ordered.and_return(true)
        expect(Legion::Extensions).to receive(:shutdown).ordered
        expect(snapshot).to receive(:checkpoint_after_drain).ordered.and_return({ success: true })
        expect(Legion::Cache).to receive(:shutdown).ordered
        2.times { service.shutdown }
      end

      %i[shutdown reload].each do |action|
        it "keeps storage open for an unacknowledged #{action} checkpoint and retries only the save" do
          allow(snapshot).to receive(:prepare_checkpoint).and_return(true)
          allow(snapshot).to receive(:checkpoint_after_drain).and_return({ success: false }, { success: true })
          expect(Legion::Data).not_to receive(:shutdown)
          expect(service.public_send(action)).to eq(stopped: false, quiescing: true, component: :extensions)
          expect(Legion::Cache).not_to have_received(:shutdown)
          service.shutdown
          expect(snapshot).to have_received(:prepare_checkpoint).once
          expect(snapshot).to have_received(:checkpoint_after_drain).twice
          expect(Legion::Extensions).to have_received(:shutdown).once
          expect(Legion::Cache).to have_received(:shutdown).once
        end
      end

      it 'rejoins an overdue checkpoint without starting a second write or preparing it again' do
        entered = Queue.new
        release = Queue.new
        allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(shutdown_timeout: 0.1)
        allow(snapshot).to receive(:prepare_checkpoint).and_return(true)
        allow(snapshot).to receive(:checkpoint_after_drain) do
          entered << true
          release.pop(timeout: 5)
          { success: true }
        end
        expect(service.shutdown).to include(quiescing: true)
        expect(entered.pop(timeout: 2)).to be(true)
        expect(service.shutdown).to include(quiescing: true)
        expect(Legion::Cache).not_to have_received(:shutdown)
        release << true
        service.instance_variable_get(:@extension_drain).join(2)
        service.shutdown
        expect(snapshot).to have_received(:prepare_checkpoint).once
        expect(snapshot).to have_received(:checkpoint_after_drain).once
        expect(Legion::Cache).to have_received(:shutdown).once
      ensure
        release << true
        service.instance_variable_get(:@extension_drain)&.join(2)
      end
    end

    describe 'Memory error counters' do
      let(:tracer) { Module.new }
      let(:handle) { double('Memory', dispatchable?: true) }

      before do
        stub_const('Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer', tracer)
        allow(Legion::Extensions).to receive(:extension_handle).with('lex-agentic-memory').and_return(handle)
        allow(tracer).to receive(:setup)
        allow(tracer).to receive(:active?).and_return(true)
      end

      it 'does not start a disabled package or retire an inactive tracer' do
        allow(handle).to receive(:dispatchable?).and_return(false)
        service.send(:setup_memory_tracing)
        expect(tracer).not_to have_received(:setup)
        allow(handle).to receive(:dispatchable?).and_return(true)
        allow(tracer).to receive(:active?).and_return(false)
        service.send(:setup_memory_tracing)
        expect(tracer).not_to receive(:shutdown)
        service.shutdown
        expect(tracer).to have_received(:setup).once
      end

      it 'retries failed counter persistence before saving the snapshot without draining actors again' do
        allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:bind_maintenance!)
        service.send(:setup_memory_tracing)
        snapshot = stub_const('Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot', Module.new)
        allow(snapshot).to receive(:prepare_checkpoint).and_return(true)
        allow(snapshot).to receive(:checkpoint_after_drain).and_return({ success: true })
        allow(tracer).to receive(:shutdown).and_return({ success: false }, { success: true })
        expect(service.reload).to include(quiescing: true, component: :extensions)
        expect(snapshot).not_to have_received(:checkpoint_after_drain)
        expect(Legion::Cache).not_to have_received(:shutdown)
        service.shutdown
        expect(Legion::Extensions).to have_received(:shutdown).once
        expect(tracer).to have_received(:shutdown).twice
        expect(snapshot).to have_received(:checkpoint_after_drain).once
        expect(Legion::Cache).to have_received(:shutdown).once
      end
    end

    it 'shuts down the network watchdog first' do
      service.shutdown
      expect(service).to have_received(:shutdown_network_watchdog)
    end

    %i[shutdown reload].each do |operation|
      it "keeps tools and shared dependencies open while a cancelled timer finishes during #{operation}" do
        expect(Legion::Dispatch).not_to receive(:shutdown)
        expect(Legion::Tools::Registry).not_to receive(:clear)
        expect(Legion::Tools::EmbeddingCache).not_to receive(:clear_memory)
        allow(Legion::Extensions).to receive(:shutdown).and_return(:quiescing)
        expect(service.public_send(operation)).to eq(stopped: false, quiescing: true, component: :extensions)
        expect(Legion::Settings[:client]).to include(ready: false, shutting_down: true)
        expect(Legion::Cache).not_to have_received(:shutdown)
        expect(Legion::Transport::Connection).not_to have_received(:shutdown)
        expect(Legion::Crypt).not_to have_received(:shutdown)
      end
    end

    it 'does not reload over interrupted extension cleanup even when the timer has returned' do
      allow(Legion::Extensions).to receive(:shutdown).and_raise(Timeout::Error)
      allow(Legion::Extensions).to receive(:timers_pending?).and_return(false)
      expect(Legion::Data).not_to receive(:shutdown)
      expect(service.reload).to eq(stopped: false, quiescing: true, component: :extensions)
      expect(Legion::Cache).not_to have_received(:shutdown)
    end

    it 'does not interpret an exited worker as a completed drain' do
      attempts = 0
      allow(Legion::Extensions).to receive(:shutdown) do
        attempts += 1
        Thread.exit if attempts == 1
      end
      expect(service.shutdown).to eq(stopped: false, quiescing: true, component: :extensions)
      expect(Legion::Cache).not_to have_received(:shutdown)
      2.times { service.shutdown }
      expect(Legion::Extensions).to have_received(:shutdown).twice
      expect(Legion::Cache).to have_received(:shutdown).once
    end

    it 'returns promptly when the active local job requests shutdown and keeps admission closed until restart' do
      keys = %i[@loaded_extensions @running_instances @subscription_pool @extensions @packaged_extension_paths]
      previous = keys.to_h { |key| [key, Legion::Extensions.instance_variable_get(key)] }
      Legion::Extensions.instance_variable_set(:@loaded_extensions, [])
      Legion::Extensions.instance_variable_set(:@running_instances, Concurrent::Array.new)
      Legion::Extensions.instance_variable_set(:@subscription_pool, nil)
      allow(Legion::Extensions).to receive(:shutdown).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(shutdown_timeout: 8)
      result = Queue.new
      release = Queue.new
      Legion::Dispatch.reset!
      Legion::Dispatch.submit do
        result << service.shutdown
        release.pop(timeout: 10)
      end
      expect(result.pop(timeout: 2)).to eq(stopped: false, quiescing: true, component: :extensions)
      expect(Legion::Cache).not_to have_received(:shutdown)
      expect(Legion::Dispatch.submit { result << :early }).to be(false)
      release << true
      service.shutdown
      expect(Legion::Cache).to have_received(:shutdown).once
      expect(Legion::Dispatch.submit { result << :late }).to be(false)
      service.setup_dispatch
      Legion::Dispatch.submit { result << :restarted }
      expect(result.pop(timeout: 2)).to eq(:restarted)
    ensure
      release << true
      service.instance_variable_get(:@extension_drain)&.join(2)
      Legion::Dispatch.reset!
      previous.each { |key, value| Legion::Extensions.instance_variable_set(key, value) }
    end

    it 'rejects an invalid deadline instead of leaving the host permanently quiescent' do
      [0, -1, nil, Float::INFINITY, Float::NAN].each do |invalid|
        allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(shutdown_timeout: invalid)
        expect { service.drain_extensions }.to raise_error(ArgumentError, /extensions.shutdown_timeout/)
      end
      expect(Legion::Extensions).not_to have_received(:shutdown)
    end

    it 'preserves an admitted drain when the caller is interrupted' do
      entered = Queue.new
      release = Queue.new
      allow(Legion::Extensions).to receive(:shutdown) do
        entered << true
        release.pop(timeout: 5)
      end
      caller_thread = Thread.new do
        Thread.current.report_on_exception = false
        service.shutdown
      end
      expect(entered.pop(timeout: 2)).to be(true)
      caller_thread.raise(Interrupt)
      expect { caller_thread.value }.to raise_error(Interrupt)
      release << true
      expect(service.instance_variable_get(:@extension_drain).join(2)).not_to be_nil
      service.shutdown
      expect(Legion::Extensions).to have_received(:shutdown).once
      expect(Legion::Cache).to have_received(:shutdown).once
    ensure
      release << true
      caller_thread.join(2) if caller_thread&.alive?
      service.instance_variable_get(:@extension_drain)&.join(2)
    end

    it 'reports an overdue drain and rejoins the same worker without interrupting the final write' do
      entered = Queue.new
      release = Queue.new
      written = Queue.new
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(shutdown_timeout: 0.1)
      allow(Legion::Extensions).to receive(:shutdown) do
        entered << true
        release.pop(timeout: 5)
        written << true
      end
      expect(service.shutdown).to eq(stopped: false, quiescing: true, component: :extensions)
      expect(entered.pop(timeout: 2)).to be(true)
      expect(Legion::Cache).not_to have_received(:shutdown)
      release << true
      expect(written.pop(timeout: 2)).to be(true)
      service.shutdown
      expect(Legion::Extensions).to have_received(:shutdown).once
      expect(Legion::Cache).to have_received(:shutdown).once
    ensure
      release << true
      service.instance_variable_get(:@extension_drain)&.join(2)
    end

    it 'retries a partial drain reported after the first caller stopped waiting' do
      release = Queue.new
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(shutdown_timeout: 0.1)
      first = true
      allow(Legion::Extensions).to receive(:shutdown) do
        if first
          first = false
          release.pop(timeout: 5)
          :quiescing
        end
      end
      expect(service.drain_extensions).to be(false)
      release << true
      expect(service.drain_extensions).to be(true)
      expect(Legion::Extensions).to have_received(:shutdown).twice
    ensure
      release << true
      service.instance_variable_get(:@extension_drain)&.join(2)
    end

    it 'keeps a concurrent reload or shutdown from releasing another caller’s drain lock' do
      entered = Queue.new
      release = Queue.new
      allow(service).to receive(:drain_gaia) do
        entered << true
        release.pop(timeout: 5)
        false
      end
      owner = Thread.new { service.reload }
      expect(entered.pop(timeout: 2)).to be(true)
      expect(service.reload).to eq(stopped: false, quiescing: true, component: :service)
      expect(service.shutdown).to eq(stopped: false, quiescing: true, component: :service)
      release << true
      expect(owner.value).to eq(stopped: false, quiescing: true, component: :gaia)
      expect(service).to have_received(:drain_gaia).once
    ensure
      release << true
      owner&.join(2)
    end

    it 'wraps each component shutdown in a timeout' do
      allow(Legion::Extensions).to receive(:shutdown).and_raise(Timeout::Error)

      start = Time.now
      service.shutdown
      elapsed = Time.now - start

      expect(elapsed).to be < 2.0
    end

    it 'continues shutting down other components when an independent cache teardown times out' do
      allow(Legion::Cache).to receive(:shutdown).and_raise(Timeout::Error)

      service.shutdown

      expect(Legion::Cache).to have_received(:shutdown)
      expect(Legion::Transport::Connection).to have_received(:shutdown)
      expect(Legion::Crypt).to have_received(:shutdown)
    end
  end

  describe '#setup_network_watchdog' do
    it 'does nothing when watchdog is not enabled' do
      allow(Legion::Settings).to receive(:dig).with(:network, :watchdog, :enabled).and_return(nil)

      service.setup_network_watchdog
      expect(service.instance_variable_get(:@network_watchdog)).to be_nil
    end

    it 'creates a timer task when enabled' do
      allow(Legion::Settings).to receive(:dig).with(:network, :watchdog, :enabled).and_return(true)
      allow(Legion::Settings).to receive(:dig).with(:network, :watchdog, :failure_threshold).and_return(3)
      allow(Legion::Settings).to receive(:dig).with(:network, :watchdog, :check_interval).and_return(60)
      allow(service).to receive(:network_healthy?).and_return(true)

      service.setup_network_watchdog
      watchdog = service.instance_variable_get(:@network_watchdog)
      expect(watchdog).to be_a(Concurrent::TimerTask)

      # Clean up
      watchdog.shutdown
    end
  end

  describe '#shutdown_network_watchdog' do
    it 'shuts down the watchdog timer if running' do
      timer = instance_double(Concurrent::TimerTask)
      allow(timer).to receive(:shutdown)
      service.instance_variable_set(:@network_watchdog, timer)

      service.shutdown_network_watchdog

      expect(timer).to have_received(:shutdown)
      expect(service.instance_variable_get(:@network_watchdog)).to be_nil
    end

    it 'does nothing when no watchdog is running' do
      expect { service.shutdown_network_watchdog }.not_to raise_error
    end
  end

  describe '#network_healthy?' do
    before do
      allow(Legion::Settings).to receive(:[]).with(:transport).and_return({ connected: false })
      allow(Legion::Settings).to receive(:[]).with(:data).and_return({ connected: false })
      allow(Legion::Settings).to receive(:[]).with(:cache).and_return({ connected: false })
    end

    it 'returns true in lite mode' do
      transport_conn = Module.new
      stub_const('Legion::Transport::Connection', transport_conn)
      allow(transport_conn).to receive(:lite_mode?).and_return(true)

      expect(service.network_healthy?).to be true
    end

    it 'returns true when no backends are configured for checking' do
      expect(service.network_healthy?).to be true
    end

    it 'returns true when transport is connected and session is open' do
      allow(Legion::Settings).to receive(:[]).with(:transport).and_return({ connected: true })
      transport_conn = Module.new
      stub_const('Legion::Transport::Connection', transport_conn)
      allow(transport_conn).to receive(:lite_mode?).and_return(false)
      allow(transport_conn).to receive(:session_open?).and_return(true)

      expect(service.network_healthy?).to be true
    end

    it 'returns false on exception' do
      allow(Legion::Settings).to receive(:[]).with(:transport).and_raise(StandardError, 'gone')

      expect(service.network_healthy?).to be false
    end
  end
end
