# frozen_string_literal: true

require_relative 'api_spec_helper'

RSpec.describe 'Settings API' do
  include Rack::Test::Methods

  def app
    Legion::API
  end

  before(:all) { ApiSpecSetup.configure_settings }

  it 'keeps project bindings in the operator configuration only' do
    api = { project_bindings: [{ principal_id: 'system:reader', name: 'vineyard', project: 'review notes' }] }
    allow(Legion::Settings.get).to receive(:to_hash).and_return({ api: api })
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:api).and_return(api)
    %w[/api/settings /api/settings/api].each do |path|
      get path
      expect(last_response.status).to eq(200)
      expect(last_response.body).to include('[REDACTED]')
      api[:project_bindings].first.each_value { |field| expect(last_response.body).not_to include(field) }
    end
    expect(Legion::Settings).not_to receive(:set_prop)
    put '/api/settings/api', Legion::JSON.dump({ value: api }), 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(403)
  end

  describe 'operator source permissions' do
    let(:approval) { { path: 'private-selection.md', sha256: '3' * 64, scope: '4' * 64, approved: true } }
    let(:extensions) { { knowledge: { approved_sources: [approval], enabled: true } } }

    before do
      allow(Legion::Settings.get).to receive(:to_hash).and_return({ extensions: extensions })
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(extensions)
    end

    it 'redacts the full array without changing the underlying approvals' do
      %w[/api/settings /api/settings/extensions].each do |path|
        get path
        expect(last_response.status).to eq(200)
        expect(last_response.body).to include('[REDACTED]', 'enabled')
        approval.values_at(:path, :sha256, :scope).each { |value| expect(last_response.body).not_to include(value) }
      end
      expect(extensions.dig(:knowledge, :approved_sources)).to eq([approval])
    end

    it 'rejects section replacement, including omitting or changing an installed policy' do
      expect(Legion::Settings).not_to receive(:set_prop)
      [nil, {}, { knowledge: { approved_sources: [] } }].each do |value|
        put '/api/settings/extensions', Legion::JSON.dump({ value: value }), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(403)
      end
    end

    it 'prevents forging the first approval without disabling unrelated updates' do
      extensions.clear
      put '/api/settings/extensions', Legion::JSON.dump({ value: { knowledge: { approved_sources: [approval] } } }), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(403)
      expect(last_response.body).not_to include(approval[:path])
      expect(Legion::Settings).to receive(:set_prop).with(:extensions, { sample: { enabled: true } })
      put '/api/settings/extensions', Legion::JSON.dump({ value: { sample: { enabled: true } } }), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(200)
    end
  end

  describe 'GET /api/settings' do
    it 'returns settings with sensitive values redacted' do
      get '/api/settings'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to be_a(Hash)
    end
  end

  describe 'GET /api/settings/:key' do
    it 'returns a specific setting' do
      get '/api/settings/client'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:key]).to eq('client')
    end

    it 'returns 404 for unknown setting' do
      get '/api/settings/nonexistent_setting_xyz'
      expect(last_response.status).to eq(404)
    end
  end

  describe 'PUT /api/settings/:key' do
    it 'rejects writes to read-only sections' do
      put '/api/settings/crypt', Legion::JSON.dump({ value: 'test' }), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(403)
    end

    it 'rejects writes to transport section' do
      put '/api/settings/transport', Legion::JSON.dump({ value: 'test' }), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(403)
    end

    it 'requires a value field' do
      put '/api/settings/test_key', Legion::JSON.dump({ other: 'field' }), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(422)
    end
  end
end
