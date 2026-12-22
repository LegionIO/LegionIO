# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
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
    def private_env(path:, **)
      Rack::MockRequest.env_for(
        "#{path}?hint=private-placeholder", method: 'POST', input: 'private-placeholder',
        'HTTP_AUTHORIZATION' => 'Bearer private-placeholder', 'HTTP_REFERER' => 'private-placeholder',
        'HTTP_USER_AGENT' => 'private-placeholder', 'HTTP_X_FORWARDED_FOR' => 'private-placeholder'
      )
    end

    %w[/api/gaia/concepts/private-placeholder/feedback /api/gaia/goals/private-placeholder
       /api/coldstart/ingest /api/llm/inference /v1/responses /v1/messages /api/auth/callback /api/channels/teams/webhook].each do |path|
      it "does not log raw request fields on #{path}" do
        messages = []
        allow(app.log).to receive(:info) { |message| messages << message }
        response = app.call(private_env(path: path))
        expect(response.first).to eq(200)
        expect(messages.join).to include('POST', '200', 'private')
        expect(messages.join).not_to include('private-placeholder')
      end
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
      origin = { task_id: 'private-task', conversation_id: 'private-conversation', chain_id: 'private-chain' }
      Thread.current[:legion_context] = origin
      events = []
      allow(Legion::Logging).to receive(:async_producer?).and_return(false)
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
    end

    it 'preserves diagnostics for unrelated paths' do
      expect(described_class.private_scope(path: '/api/tasks')).to be_nil
      expect(described_class.private_scope(path: '/api/gaia_admin')).to be_nil
      expect(described_class.private_scope(path: '/v12')).to be_nil
    end
  end
end
