# frozen_string_literal: true

require 'api/api_spec_helper'
require 'legion/api/default_settings'
require 'legion/events'
require 'legion/telemetry/safety_metrics'
require 'timeout'

RSpec.describe 'POST /api/reload' do
  let(:api_app) { Class.new(Legion::API) }
  let(:api_runs) { Queue.new }
  let(:service) do
    Legion::Service.allocate.tap do |instance|
      instance.instance_variable_set(:@lifecycle_mutex, Mutex.new)
      instance.instance_variable_set(:@api_enabled, true)
    end
  end
  let(:app) do
    Legion::API::Middleware::Auth.new(api_app, enabled: true, api_keys: {
                                        'reload-admin-key'  => { roles: ['admin'] },
                                        'reload-worker-key' => { roles: ['worker'] }
                                      })
  end

  around do |example|
    original_loader = Legion::Settings.loader
    original_quit_flag = Legion::Process.quit_flag
    original_service = Legion.instance_variable_get(:@service)
    Legion::Settings.loader = Legion::Settings::Loader.new
    Legion::Settings.merge_settings(:api, Legion::API::Settings.default)
    Legion::Settings[:client][:ready] = true
    Legion::Process.quit_flag = Concurrent::AtomicBoolean.new(false)
    Legion.instance_variable_set(:@service, service)
    example.run
  ensure
    Legion.instance_variable_set(:@service, original_service)
    Legion::Process.quit_flag = original_quit_flag
    Legion::Settings.loader = original_loader
  end

  before do
    stub_const('Legion::API', api_app)
    allow(api_app).to receive_messages(running?: true, quit!: nil)
    allow(api_app).to receive(:run!) do
      release = Concurrent::Event.new
      api_runs << Thread.current
      release.wait
    end
    allow(service).to receive(:port_in_use?).and_return(false)
    allow(service).to receive(:register_extension_routes_with_api_router)
    allow(service).to receive(:reload).and_wrap_original do |method, *args|
      @reload_thread = Thread.current
      method.call(*args)
    end
    allow(Legion::Readiness).to receive(:mark_ready)
    allow(Legion::Readiness).to receive(:mark_not_ready)
    allow(Legion::Extensions).to receive(:shutdown).and_return(false)
    Legion::Telemetry::SafetyMetrics.instance_variable_set(:@escalation_count, 0)
    allow(Legion::Settings).to receive(:dig).and_call_original
    allow(Legion::Settings).to receive(:dig).with(:telemetry, :safety, :enabled).and_return(true)
    Legion::Telemetry::SafetyMetrics.start
    allow(Legion::Events).to receive(:emit).and_call_original
    service.setup_api
    @initial_api_thread = Timeout.timeout(2) { api_runs.pop }
  end

  after do
    Legion::Telemetry::SafetyMetrics.stop
    @response_body.close if @response_body.respond_to?(:close)
    @reload_thread&.join(2)
    service.shutdown_api
  end

  it 'rejects anonymous reloads even when the global authentication middleware is disabled' do
    status, _, @response_body = api_app.call(Rack::MockRequest.env_for('/api/reload', method: 'POST'))
    expect(status).to eq(401)
    expect(Legion::Telemetry::SafetyMetrics.scope_escalation_total).to eq(0)
    expect(Legion::Events).not_to have_received(:emit).with('rbac.denied', any_args)
    expect(@initial_api_thread.alive?).to be true
    expect(api_runs).to be_empty
  end

  it 'rejects an authenticated worker without an administrator role and records one denial' do
    expect do
      status, _, @response_body = app.call(Rack::MockRequest.env_for('/api/reload', method: 'POST',
                                                                       'HTTP_X_API_KEY' => 'reload-worker-key'))
      expect(status).to eq(403)
    end.to change(Legion::Telemetry::SafetyMetrics, :scope_escalation_total).by(1)

    expect(Legion::Events).to have_received(:emit).with(
      'rbac.denied', source: 'api.reload', reason: 'administrator_role_required'
    ).once
    expect(@initial_api_thread.alive?).to be true
    expect(api_runs).to be_empty
  end

  it 'sends the administrator acknowledgement before reloading and preserves the process on an incomplete drain' do
    status, _, @response_body = app.call(Rack::MockRequest.env_for('/api/reload', method: 'POST',
                                                                       'HTTP_X_API_KEY' => 'reload-admin-key'))
    response_text = +''
    @response_body.each { |chunk| response_text << chunk }

    expect(status).to eq(202)
    expect(Legion::JSON.load(response_text)[:data][:status]).to eq('reload_requested')
    expect(Legion::Telemetry::SafetyMetrics.scope_escalation_total).to eq(0)
    expect(Legion::Events).not_to have_received(:emit).with('rbac.denied', any_args)
    expect(@initial_api_thread.alive?).to be true
    expect(api_runs).to be_empty

    @response_body.close
    restored_thread = Timeout.timeout(2) { api_runs.pop }
    expect(@reload_thread.join(2)).to eq(@reload_thread)

    expect(@initial_api_thread.alive?).to be false
    expect(restored_thread.alive?).to be true
    expect(Legion::Process.quit_flag.true?).to be false
    expect(Legion::Settings[:client][:ready]).to be false
  end
end
