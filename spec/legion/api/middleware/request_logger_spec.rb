# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
require 'sinatra/namespace'
require 'legion/api/middleware/request_logger'

RSpec.describe Legion::API::Middleware::RequestLogger do
  let(:inner_app) do
    ->(_env) { [200, { 'content-type' => 'text/plain' }, ['OK']] }
  end

  let(:app) { described_class.new(inner_app) }

  it 'passes request through and returns response' do
    status, _, body = app.call(Rack::MockRequest.env_for('/api/tasks'))
    expect(status).to eq(200)
    expect(body).to eq(['OK'])
  end

  it 'logs request with method, path, status, and duration' do
    expect(app.log).to receive(:info).with(%r{\[api\]\[request-start\] GET /api/tasks}).ordered
    expect(app.log).to receive(:info).with(%r{\[api\] GET /api/tasks 200 \d+(\.\d+)?ms}).ordered
    app.call(Rack::MockRequest.env_for('/api/tasks'))
  end

  it 'logs error and re-raises on failure' do
    error_app = ->(_env) { raise StandardError, 'boom' }
    logger_app = described_class.new(error_app)

    expect(logger_app).to receive(:handle_exception) do |failure, **context|
      expect(failure.message).to eq('boom')
      expect(context).to include(level: :error, operation: :api_request, handled: false, method_path: 'GET /api/tasks', status: 500)
      expect(context[:duration_ms]).to be >= 0
    end
    expect { logger_app.call(Rack::MockRequest.env_for('/api/tasks')) }.to raise_error(StandardError, 'boom')
  end

  it 'reports duration in milliseconds' do
    allow(app.log).to receive(:info)
    app.call(Rack::MockRequest.env_for('/api/tasks'))
    expect(app.log).to have_received(:info).with(/\d+\.\d+ms/)
  end

  describe 'private requests' do
    let(:registered) do
      Class.new(Sinatra::Base) do
        register Sinatra::Namespace
        namespace '/v1/messages' do
          post('') { 'OK' }
          post('/count_tokens') { 'OK' }
          post('/batches/:id/cancel') { 'OK' }
        end
        %w[/v1/responses /v1/chat/completions /v1/embeddings /v1/completions /v1/new-endpoint
           /api/coldstart/ingest /api/llm/inference /api/gaia/dream /api/channels/teams/webhook /api/auth/callback].each do |path|
          post(path) { 'OK' }
        end
        get('/v1/conversations/:id/items/:item_id') { 'OK' }
        post('/api/gaia/concepts/:concept_id/feedback') { 'OK' }
        get('/v1/models/private-placeholder') { 'OK' }
        get('/v1/models/vendor/private-placeholder') { 'OK' }
        get('/v1/models/:id') { 'OK' }
        post(%r{/v1/pattern/[^/]+}) { 'OK' }
        post('/api/:category/:name') { 'OK' }
      end
    end

    before { allow(Legion::API).to receive(:routes).and_return(registered.routes) }

    def private_env(path:, method: 'POST', **)
      Rack::MockRequest.env_for(
        "#{path}?hint=private-placeholder", method: method, input: 'private-placeholder',
        'HTTP_AUTHORIZATION' => 'Bearer private-placeholder', 'HTTP_REFERER' => 'private-placeholder',
        'HTTP_USER_AGENT' => 'private-placeholder', 'HTTP_X_FORWARDED_FOR' => 'private-placeholder',
        'HTTP_ORIGIN' => 'private-placeholder', 'sinatra.route' => 'private-placeholder'
      )
    end

    def expect_route(path:, label:, method: 'POST', **)
      messages = []
      allow(app.log).to receive(:info) { |message| messages << message }
      response = app.call(private_env(path: path, method: method))
      expect(response.first).to eq(200)
      expect(messages.size).to eq(2)
      expect(messages.first).to eq("[api][request-start] #{method} #{label}")
      expect(messages.last).to match(/\A\[api\] #{method} #{Regexp.escape(label)} 200 \d+(?:\.\d+)?ms\z/)
    end

    %w[/v1/responses /v1/messages /v1/messages/count_tokens /v1/chat/completions /v1/embeddings /v1/completions /v1/new-endpoint
       /api/llm/inference/v1/responses /api/llm/inference/v1/chat/completions /api/llm/inference/v1/embeddings
       /api/coldstart/ingest /api/llm/inference /api/gaia/dream /api/channels/teams/webhook].each do |path|
      it "logs just the endpoint on start and completion for #{path}" do
        expect_route(path: path, label: path)
      end
    end

    it 'uses registered Sinatra parameter names for dynamic paths, including inference aliases' do
      expect_route(method: 'GET', path: '/v1/conversations/private-placeholder/items/other',
                   label: '/v1/conversations/:id/items/:item_id')
      expect_route(method: 'GET', path: '/api/llm/inference/v1/conversations/private-placeholder/items/other',
                   label: '/api/llm/inference/v1/conversations/:id/items/:item_id')
      expect_route(path: '/v1/messages/batches/private-placeholder/cancel', label: '/v1/messages/batches/{id}/cancel')
      expect_route(path: '/api/gaia/concepts/private-placeholder/feedback', label: '/api/gaia/concepts/:concept_id/feedback')
    end

    it 'retains the inference endpoint and original failure class without publishing the underlying payload' do
      logger = described_class.new(->(_env) { raise ArgumentError, 'private-placeholder' })
      expect(logger).to receive(:handle_exception) do |error, **context|
        expect(error.error_class).to eq('ArgumentError')
        expect(context).to include(operation: :api_request, method_path: 'POST /v1/responses', status: 500, handled: false)
        expect([error.message, context].to_s).not_to include('private-placeholder')
      end
      expect { logger.call(private_env(path: '/v1/responses')) }.to raise_error(Legion::Exception::PrivateError)
    end

    it 'keeps unknown suffixes and configured literal model IDs out of the logs' do
      expect_route(method: 'GET', path: '/v1/models/private-placeholder', label: '/v1/models/:id')
      expect_route(method: 'GET', path: '/v1/models/vendor/private-placeholder', label: '/v1/models/:id')
      expect_route(method: 'GET', path: '/v1/%6Dodels/vendor/private-placeholder', label: '/v1/models/:id')
      expect_route(method: 'GET', path: '/v%31/models/vendor/private-placeholder', label: '/v1/models/:id')
      expect_route(method: 'GET', path: '/api/llm/inference/v1/models/vendor/private-placeholder', label: '/api/llm/inference/v1/models/:id')
      expect_route(path: '/v1/private-placeholder', label: '/v1')
      expect_route(path: '/v1/pattern/private-placeholder', label: '/v1')
      expect_route(path: '/v1/responses/private-placeholder/extra', label: '/v1')
      expect_route(path: '/api/auth/callback', label: '/api/auth')
      expect_route(path: '/api/gaia/goals/private-placeholder', label: '/api/gaia')
    end

    it 'keeps the original route through a downstream rewrite and warns on slow requests' do
      now = 10.0
      downstream = lambda do |env|
        now += 6.0
        env['PATH_INFO'] = '/v1/private-placeholder'
        [429, {}, []]
      end
      logger = described_class.new(downstream)
      allow(::Process).to receive(:clock_gettime).and_call_original
      allow(::Process).to receive(:clock_gettime).with(::Process::CLOCK_MONOTONIC) { now }
      expect(logger.log).to receive(:info).with('[api][request-start] POST /api/llm/inference/v1/messages').ordered
      expect(logger.log).to receive(:warn).with('[api] POST /api/llm/inference/v1/messages 429 6000.0ms').ordered
      expect(logger.call(private_env(path: '/api/llm/inference/v1/messages')).first).to eq(429)
    end

    it 'propagates a generic failure without leaking private exception details into the next logger' do
      endpoint = ->(_env) { raise ArgumentError, 'private-placeholder' }
      failure = described_class.new(endpoint)
      expect(failure).to receive(:handle_exception) do |error, **context|
        expect(error.message).to eq('Private request failed')
        expect(error.backtrace).not_to be_empty
        expect(error.backtrace).to all(match(%r{\Alegion/[^:]+\.rb:\d+\z}))
        expect(error.cause).to be_nil
        expect(context).to include(level: :error, operation: :api_request, method_path: 'POST /api/gaia', error_class: 'ArgumentError')
        expect(context.to_s).not_to include('private-placeholder')
      end
      expect { failure.call(private_env(path: '/api/gaia/concepts/private-placeholder')) }
        .to raise_error(RuntimeError, 'Private request failed') { |e| expect(e.cause).to be_nil }
    end

    it 'omits private task and conversation identifiers from native exception events and restores the caller context' do
      previous = Thread.current[:legion_context]
      logging_settings = Legion::Logging.current_settings
      expect(Legion::Logging.setup(**logging_settings, async: false)).to be(true)
      origin = { task_id: 'private-task', conversation_id: 'private-conversation', chain_id: 'private-chain' }
      Thread.current[:legion_context] = origin
      events = []
      allow(Legion::Logging).to receive(:publish_exception) { |event:, **| events << event }

      endpoint = lambda do |_env|
        expect(Thread.current[:legion_context]).to equal(origin)
        raise 'private-payload'
      end
      failure = described_class.new(endpoint)
      expect { failure.call(private_env(path: '/api/gaia/goals/private-placeholder')) }.to raise_error(Legion::Exception::PrivateError)
      expect(events.length).to eq(1)
      expect(events.first.values_at(:task_id, :conversation_id, :chain_id)).to all(be_nil)
      expect(events.first.to_s).not_to include('private-payload', 'private-placeholder')
      expect(Thread.current[:legion_context]).to equal(origin)
    ensure
      Thread.current[:legion_context] = previous
      if logging_settings
        expect(Legion::Logging.setup(**logging_settings)).to be(true)
        expect(Legion::Logging.current_settings).to eq(logging_settings)
      end
    end

    it 'preserves diagnostics for unrelated paths' do
      expect(described_class.private_scope(path: '/v1/responses')).to eq('/v1')
      expect(described_class.private_scope(path: '/api/tasks')).to be_nil
      expect(described_class.private_scope(path: '/api/gaia_admin')).to be_nil
      expect(described_class.private_scope(path: '/v12')).to be_nil
    end
  end
end
