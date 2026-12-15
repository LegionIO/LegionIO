# frozen_string_literal: true

require 'spec_helper'
require 'sinatra/base'
require 'puma'
require 'legion/api/default_settings'
require 'timeout'

RSpec.describe Legion::Service do
  let(:service) do
    described_class.allocate.tap do |instance|
      instance.instance_variable_set(:@lifecycle_mutex, Mutex.new)
      instance.instance_variable_set(:@api_enabled, true)
    end
  end
  let(:api_defaults) { Legion::API::Settings.default }
  let(:api_runs) { Queue.new }

  around do |example|
    original_loader = Legion::Settings.loader
    original_quit_flag = Legion::Process.quit_flag
    Legion::Settings.loader = Legion::Settings::Loader.new
    Legion::Settings.merge_settings(:api, api_defaults)
    Legion::Settings[:client][:ready] = true
    Legion::Process.quit_flag = Concurrent::AtomicBoolean.new(false)
    example.run
  ensure
    Legion::Process.quit_flag = original_quit_flag
    Legion::Settings.loader = original_loader
  end

  before do
    api_server = Class.new
    allow(api_server).to receive_messages(set: nil, use: nil, running?: true, quit!: nil)
    allow(api_server).to receive(:run!) do
      release = Concurrent::Event.new
      api_runs << [Thread.current, release]
      release.wait
    end
    stub_const('Legion::API', api_server)
    allow(service).to receive(:require).and_return(true)
    allow(service).to receive(:port_in_use?).and_return(false)
    allow(service).to receive(:register_extension_routes_with_api_router)
    allow(Legion::Readiness).to receive(:mark_ready)
    allow(Legion::Readiness).to receive(:mark_not_ready)
    allow(Legion::Extensions).to receive(:shutdown).and_return(false)
  end

  after do
    service.shutdown_api
  end

  it 'joins an intentionally stopped API thread without requesting process exit' do
    service.setup_api
    api_thread, = Timeout.timeout(2) { api_runs.pop }

    service.shutdown_api

    expect(api_thread.alive?).to be false
    expect(Legion::Process.quit_flag.true?).to be false
  end

  it 'still requests process exit if the active API server exits unexpectedly' do
    service.setup_api
    api_thread, release = Timeout.timeout(2) { api_runs.pop }

    release.set
    expect(api_thread.join(2)).to eq(api_thread)
    expect(Legion::Process.quit_flag.true?).to be true
  end

  it 'restores the API after an incomplete reload while keeping the service unready' do
    service.setup_api
    old_thread, = Timeout.timeout(2) { api_runs.pop }

    expect(service.reload).to be false
    new_thread, = Timeout.timeout(2) { api_runs.pop }

    expect(old_thread.alive?).to be false
    expect(new_thread.alive?).to be true
    expect(new_thread).not_to eq(old_thread)
    expect(Legion::Process.quit_flag.true?).to be false
    expect(Legion::Settings[:client][:ready]).to be false
  end

  it 'restores the API and permits another reload after actor cancellation raises' do
    service.setup_api
    old_thread, = Timeout.timeout(2) { api_runs.pop }
    allow(Legion::Extensions).to receive(:shutdown).and_raise(IOError, 'cancel failed')

    expect(service.reload).to be false
    restored_thread, = Timeout.timeout(2) { api_runs.pop }
    expect(old_thread.alive?).to be false
    expect(restored_thread.alive?).to be true
    expect(Legion::Process.quit_flag.true?).to be false

    allow(Legion::Extensions).to receive(:shutdown).and_return(false)
    expect(service.reload).to be false
    retried_thread, = Timeout.timeout(2) { api_runs.pop }
    expect(restored_thread.alive?).to be false
    expect(retried_thread.alive?).to be true
  end

  it 'handles a real SIGHUP through the process and service without setting the quit flag' do
    original_service = Legion.instance_variable_get(:@service)
    original_signals = {}
    %w[SIGHUP SIGINT SIGTERM].each { |signal| original_signals[signal] = Signal.trap(signal, 'IGNORE') }
    process = Legion::Process.new({})
    process.instance_variable_set(:@quit, Legion::Process.quit_flag)
    Legion.instance_variable_set(:@service, service)
    service.setup_api
    old_thread, = Timeout.timeout(2) { api_runs.pop }
    process.trap_signals

    ::Process.kill('HUP', ::Process.pid)
    new_thread, = Timeout.timeout(2) { api_runs.pop }
    service.instance_variable_get(:@lifecycle_mutex).synchronize do
      expect(old_thread.alive?).to be false
      expect(new_thread.alive?).to be true
      expect(process.quit).to be false
    end
  ensure
    original_signals&.each { |signal, handler| Signal.trap(signal, handler) }
    Legion.instance_variable_set(:@service, original_service)
  end

  it 'does not let rejected concurrent reloads release the active lifecycle owner' do
    entered = Concurrent::Event.new
    release = Concurrent::Event.new
    drain_count = 0
    allow(Legion::Extensions).to receive(:shutdown) do
      drain_count += 1
      entered.set
      release.wait
      false
    end
    threads = [Thread.new { service.reload }]
    expect(entered.wait(2)).to be true

    2.times do
      threads << Thread.new { service.reload }
      expect(threads.last.join(2)).to eq(threads.last)
      expect(threads.last.value).to be false
    end
    expect(drain_count).to eq(1)
  ensure
    release&.set
    threads&.each { |thread| thread.join(2) }
  end
end
