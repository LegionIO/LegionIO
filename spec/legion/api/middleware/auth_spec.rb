# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
require 'legion/api/middleware/auth'

RSpec.describe Legion::API::Middleware::Auth do
  include Rack::Test::Methods

  let(:inner_app) do
    ->(_env) { [200, { 'content-type' => 'text/plain' }, ['OK']] }
  end

  let(:signing_key) { 'test-secret-key-32bytes-long!!' }
  let(:api_keys) { { 'valid-key-123' => { worker_id: 'w-1', owner_msid: 'user@test' } } }

  let(:app) do
    described_class.new(inner_app, enabled: true, signing_key: signing_key, api_keys: api_keys)
  end

  describe 'when auth is disabled' do
    let(:app) { described_class.new(inner_app, enabled: false) }

    it 'passes all requests through' do
      status, = app.call(Rack::MockRequest.env_for('/api/tasks'))
      expect(status).to eq(200)
    end
  end

  describe 'skip paths' do
    it 'skips /api/health' do
      status, = app.call(Rack::MockRequest.env_for('/api/health'))
      expect(status).to eq(200)
    end

    it 'skips /api/ready' do
      status, = app.call(Rack::MockRequest.env_for('/api/ready'))
      expect(status).to eq(200)
    end

    it 'skips /api/openapi.json' do
      status, = app.call(Rack::MockRequest.env_for('/api/openapi.json'))
      expect(status).to eq(200)
    end

    it 'skips /metrics' do
      status, = app.call(Rack::MockRequest.env_for('/metrics'))
      expect(status).to eq(200)
    end

    it 'skips /api/auth/token' do
      status, = app.call(Rack::MockRequest.env_for('/api/auth/token'))
      expect(status).to eq(200)
    end

    it 'skips a legitimate bounded sub-path (e.g. /api/health/live)' do
      status, = app.call(Rack::MockRequest.env_for('/api/health/live'))
      expect(status).to eq(200)
    end
  end

  describe 'skip path prefix-bypass hardening (CWE-284)' do
    # Prefix matching would have let these bypass auth; segment-bounded
    # matching must require auth (401) for paths that merely share a prefix.
    bypass_paths = %w[
      /api/healthily_fake
      /api/health_admin_backdoor
      /api/ready_to_explode
      /api/auth/tokens_dump
      /api/auth/authorized_mimic
      /metrics_debug
    ]

    bypass_paths.each do |path|
      it "requires auth for #{path} (does not treat it as a skip path)" do
        status, = app.call(Rack::MockRequest.env_for(path))
        expect(status).to eq(401)
      end
    end
  end

  describe 'missing auth' do
    it 'returns 401 for requests without auth' do
      status, headers, body = app.call(Rack::MockRequest.env_for('/api/tasks'))
      expect(status).to eq(401)
      expect(headers['content-type']).to eq('application/json')
      parsed = Legion::JSON.load(body.first)
      expect(parsed[:error][:message]).to include('missing Authorization')
    end
  end

  describe 'authorization header parsing' do
    it 'accepts horizontal separators and sends just the credential to the correct verifier' do
      expect(app).to receive(:verify_token).with('sample-jwt').and_return(sub: 'reader')
      expect(app).to receive(:verify_negotiate).with('sample-ticket').and_return(claims: { sub: 'reader' })

      ["bEaReR  \t sample-jwt", "NEGOTIATE\t sample-ticket"].each do |value|
        env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_AUTHORIZATION' => value)
        expect(app.call(env).first).to eq(200)
      end
    end

    %w[Bearer Negotiate].each do |scheme|
      it "rejects missing or malformed #{scheme} credentials before verification or API key fallback" do
        expect(app).not_to receive(:verify_token)
        expect(app).not_to receive(:verify_negotiate)
        expect(inner_app).not_to receive(:call)
        [' ' * 8192, "\t", ' two values', " token\r\n"].each do |suffix|
          env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_AUTHORIZATION' => scheme + suffix, 'HTTP_X_API_KEY' => 'valid-key-123')
          expect(app.call(env).first).to eq(401)
        end
      end
    end
  end

  describe 'Teams bot verification' do
    let(:path) { '/api/channels/teams/webhook' }
    let(:routes) { Module.new }
    let(:router) { double('Router', library_routes: { 'gaia' => routes }) }
    let(:env) { Rack::MockRequest.env_for(path, method: 'POST', 'HTTP_AUTHORIZATION' => 'Bearer bot-token') }

    before do
      stub_const('Legion::Gaia::Routes', routes)
      allow(Legion::API).to receive(:router).and_return(router)
      allow(routes).to receive(:authenticates_teams_webhook?).and_return(true)
      allow(app).to receive(:verify_token).and_return(nil)
    end

    it 'delegates the original bearer to the registered verifier without a worker or user principal' do
      env['legion.auth'] = { sub: 'other' }
      env['legion.principal'] = 'other'
      env['legion.worker_id'] = 'other'
      expect(inner_app).to receive(:call) do |received|
        expect(received['HTTP_AUTHORIZATION']).to eq('Bearer bot-token')
        expect(received.values_at('legion.auth', 'legion.principal', 'legion.worker_id')).to all(be_nil)
        [401, {}, []] # The bot verifier rejected this test token.
      end
      expect(app.call(env).first).to eq(401)
    end

    it 'does not delegate other methods, paths, missing bearer headers or fallback handlers' do
      expect(inner_app).not_to receive(:call)
      expect(app.call(env.merge('REQUEST_METHOD' => 'GET')).first).to eq(401)
      expect(app.call(env.merge('PATH_INFO' => "#{path}/extra")).first).to eq(401)
      expect(app.call(env.except('HTTP_AUTHORIZATION')).first).to eq(401)
      allow(routes).to receive(:authenticates_teams_webhook?).and_return(false)
      expect(app.call(env).first).to eq(401)
      allow(routes).to receive(:authenticates_teams_webhook?).and_return(true)
      allow(router).to receive(:library_routes).and_return({ 'gaia' => Module.new })
      expect(app.call(env).first).to eq(401)
      allow(router).to receive(:library_routes).and_return({})
      expect(app.call(env).first).to eq(401)
    end
  end

  describe 'Bearer JWT auth' do
    before do
      jwt_error = Class.new(StandardError)
      jwt_mod = Module.new do
        define_method(:verify) do |token, verification_key:|
          return { worker_id: 'w-1', sub: 'user@test' } if token == 'valid-jwt' && verification_key

          raise jwt_error, 'invalid token'
        end

        module_function :verify
      end
      jwt_mod.const_set(:Error, jwt_error)
      stub_const('Legion::Crypt::JWT', jwt_mod)
    end

    it 'authenticates valid JWT token' do
      env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_AUTHORIZATION' => 'Bearer valid-jwt')
      status, = app.call(env)
      expect(status).to eq(200)
    end

    it 'sets auth env vars on valid JWT' do
      env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_AUTHORIZATION' => 'Bearer valid-jwt')
      inner = lambda do |e|
        expect(e['legion.auth_method']).to eq('jwt')
        expect(e['legion.worker_id']).to eq('w-1')
        [200, {}, ['OK']]
      end
      auth = described_class.new(inner, enabled: true, signing_key: signing_key)
      auth.call(env)
    end

    it 'returns 401 for invalid JWT' do
      env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_AUTHORIZATION' => 'Bearer bad-token')
      status, = app.call(env)
      expect(status).to eq(401)
    end
  end

  it 'separates private verifier failures from the structured event and its exception cause' do
    request = Rack::MockRequest.env_for('/api/gaia/mind', 'HTTP_AUTHORIZATION' => 'Bearer test')
    allow(Legion::Crypt::JWT).to receive(:verify) do
      error = Legion::Crypt::JWT::Error.new('private-verifier-detail')
      error.instance_variable_set(:@token, 'private-credential')
      raise error, cause: RuntimeError.new('private-verifier-cause')
    end
    expect(app).to receive(:handle_exception) do |failure, **context|
      expect(failure).to be_a(Legion::Exception::PrivateError)
      expect(failure.cause).to be_nil
      expect(failure.instance_variable_defined?(:@token)).to be(false)
      expect(failure.full_message).not_to include('private-verifier')
      expect(context).to include(level: :warn, operation: :verify_token, error_class: 'Legion::Crypt::JWT::Error')
    end
    expect(app.call(request).first).to eq(401)
  end

  it 'propagates verifier programming errors' do
    request = Rack::MockRequest.env_for('/api/gaia/mind', 'HTTP_AUTHORIZATION' => 'Bearer test')
    allow(Legion::Crypt::JWT).to receive(:verify).and_raise(NoMethodError, 'broken verifier')
    expect { app.call(request) }.to raise_error(NoMethodError, /broken verifier/)
  end

  describe 'API key auth' do
    it 'authenticates valid API key' do
      env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_X_API_KEY' => 'valid-key-123')
      status, = app.call(env)
      expect(status).to eq(200)
    end

    it 'sets auth env vars on valid API key' do
      env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_X_API_KEY' => 'valid-key-123')
      inner = lambda do |e|
        expect(e['legion.auth_method']).to eq('api_key')
        expect(e['legion.worker_id']).to eq('w-1')
        [200, {}, ['OK']]
      end
      auth = described_class.new(inner, enabled: true, api_keys: api_keys)
      auth.call(env)
    end

    it 'returns 401 for invalid API key' do
      env = Rack::MockRequest.env_for('/api/tasks', 'HTTP_X_API_KEY' => 'bad-key')
      status, = app.call(env)
      expect(status).to eq(401)
    end
  end

  describe 'auth priority' do
    before do
      jwt_error = Class.new(StandardError)
      jwt_mod = Module.new do
        define_method(:verify) do |token, verification_key:|
          return { worker_id: 'jwt-worker', sub: 'jwt-user' } if token == 'valid-jwt' && verification_key

          raise jwt_error, 'invalid'
        end

        module_function :verify
      end
      jwt_mod.const_set(:Error, jwt_error)
      stub_const('Legion::Crypt::JWT', jwt_mod)
    end

    it 'prefers JWT over API key when both provided' do
      env = Rack::MockRequest.env_for(
        '/api/tasks',
        'HTTP_AUTHORIZATION' => 'Bearer valid-jwt',
        'HTTP_X_API_KEY'     => 'valid-key-123'
      )
      inner = lambda do |e|
        expect(e['legion.auth_method']).to eq('jwt')
        [200, {}, ['OK']]
      end
      auth = described_class.new(inner, enabled: true, signing_key: signing_key, api_keys: api_keys)
      auth.call(env)
    end
  end

  describe 'unauthorized response format' do
    it 'returns JSON error body' do
      _, _, body = app.call(Rack::MockRequest.env_for('/api/tasks'))
      parsed = Legion::JSON.load(body.first)
      expect(parsed[:error]).to have_key(:code)
      expect(parsed[:error]).to have_key(:message)
      expect(parsed[:meta]).to have_key(:timestamp)
    end
  end
end
