# frozen_string_literal: true

require_relative 'api_spec_helper'
require 'legion/api/token'
require 'legion/events'
require 'legion/telemetry/safety_metrics'

RSpec.describe 'POST /api/auth/worker-token' do
  include Rack::Test::Methods

  def app
    Legion::API
  end

  before(:all) { ApiSpecSetup.configure_settings }

  let(:audience) { 'legion-worker-api' }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:valid_body) do
    { grant_type: 'client_credentials', entra_token: signed_token_for(audience) }
  end

  def signed_token_for(token_audience)
    ::JWT.encode(
      { appid: 'app-123', iss: 'https://login.microsoftonline.com/tenant-1/v2.0',
        aud: token_audience, exp: Time.now.to_i + 300 },
      signing_key, 'RS256', { kid: 'worker-spec-key' }
    )
  end

  let(:mock_worker) do
    double('worker', worker_id: 'wkr-uuid-1', owner_msid: 'owner@uhg.com',
                     lifecycle_state: 'active', entra_app_id: 'app-123')
  end

  let(:identity_entra) { { tenant_id: 'tenant-1', client_id: audience } }
  let(:rbac_entra) { nil }

  before do
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:identity).and_return({ entra: identity_entra })
    allow(Legion::Settings).to receive(:[]).with(:rbac).and_return({ entra: rbac_entra }.compact)
    stub_const('Legion::Data::Model::DigitalWorker', double('DW'))
  end

  context 'with valid Entra token' do
    before do
      allow(Legion::Crypt::JwksClient).to receive(:find_key)
        .with('https://login.microsoftonline.com/tenant-1/discovery/v2.0/keys', 'worker-spec-key')
        .and_return(signing_key.public_key)
      allow(Legion::Data::Model::DigitalWorker).to receive(:first)
        .with(entra_app_id: 'app-123').and_return(mock_worker)
      allow(Legion::API::Token).to receive(:issue_worker_token).and_return('legion-jwt-456')
    end

    it 'returns a Legion worker JWT' do
      post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:access_token]).to eq('legion-jwt-456')
      expect(body[:data][:scope]).to eq('worker')
      expect(body[:data][:worker_id]).to eq('wkr-uuid-1')
    end

    it 'issues token with correct worker_id' do
      expect(Legion::API::Token).to receive(:issue_worker_token).with(
        hash_including(worker_id: 'wkr-uuid-1', owner_msid: 'owner@uhg.com')
      ).and_return('legion-jwt-456')
      post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
    end

    context 'with safety monitoring enabled' do
      before do
        Legion::Telemetry::SafetyMetrics.instance_variable_set(:@escalation_count, 0)
        allow(Legion::Settings).to receive(:dig).and_call_original
        allow(Legion::Settings).to receive(:dig).with(:telemetry, :safety, :enabled).and_return(true)
        Legion::Telemetry::SafetyMetrics.start
        allow(Legion::Events).to receive(:emit).and_call_original
      end

      after { Legion::Telemetry::SafetyMetrics.stop }

      it 'records one identity-free denial for an authenticated inactive worker' do
        allow(mock_worker).to receive(:lifecycle_state).and_return('paused')

        expect do
          post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
        end.to change(Legion::Telemetry::SafetyMetrics, :scope_escalation_total).by(1)

        expect(last_response.status).to eq(403)
        expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('worker_not_active')
        expect(Legion::API::Token).not_to have_received(:issue_worker_token)
        expect(Legion::Events).to have_received(:emit).with(
          'rbac.denied', source: 'api.auth.worker_token', reason: 'worker_not_active'
        ).once
      end

      it 'does not count successful worker authentication as a denial' do
        expect do
          post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
        end.not_to change(Legion::Telemetry::SafetyMetrics, :scope_escalation_total)

        expect(last_response.status).to eq(200)
        expect(Legion::Events).not_to have_received(:emit).with('rbac.denied', any_args)
      end

      it 'does not count an invalid token audience as an authorization denial' do
        body = valid_body.merge(entra_token: signed_token_for('other-worker-api'))

        expect do
          post '/api/auth/worker-token', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'
        end.not_to change(Legion::Telemetry::SafetyMetrics, :scope_escalation_total)

        expect(last_response.status).to eq(401)
        expect(Legion::Events).not_to have_received(:emit).with('rbac.denied', any_args)
      end

      it 'does not count missing credentials as an authorization denial' do
        expect do
          post '/api/auth/worker-token', Legion::JSON.dump(valid_body.except(:entra_token)),
               'CONTENT_TYPE' => 'application/json'
        end.not_to change(Legion::Telemetry::SafetyMetrics, :scope_escalation_total)

        expect(last_response.status).to eq(400)
        expect(Legion::Events).not_to have_received(:emit).with('rbac.denied', any_args)
      end
    end
  end

  context 'with a token for another receiving application' do
    let(:valid_body) { super().merge(entra_token: signed_token_for('other-worker-api')) }

    before do
      allow(Legion::Crypt::JwksClient).to receive(:find_key).and_return(signing_key.public_key)
    end

    it 'returns 401 from the actual Crypt audience verifier' do
      post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(401)
      expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('invalid_token')
    end
  end

  context 'with no receiving audience configured' do
    let(:identity_entra) { { tenant_id: 'tenant-1', client_id: nil } }

    it 'returns a controlled configuration failure before verification' do
      expect(Legion::Crypt::JWT).not_to receive(:verify_with_jwks)
      post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(500)
      expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('entra_audience_not_configured')
    end
  end

  context 'with invalid grant_type' do
    it 'returns 400' do
      body = valid_body.merge(grant_type: 'authorization_code')
      post '/api/auth/worker-token', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(400)
    end
  end

  context 'with missing entra_token' do
    it 'returns 400' do
      body = valid_body.except(:entra_token)
      post '/api/auth/worker-token', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(400)
    end
  end

  context 'with expired Entra token' do
    before do
      allow(Legion::Crypt::JWT).to receive(:verify_with_jwks)
        .and_raise(Legion::Crypt::JWT::ExpiredTokenError, 'expired')
    end

    it 'returns 401' do
      post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(401)
    end
  end

  context 'when worker not found' do
    before do
      allow(Legion::Crypt::JWT).to receive(:verify_with_jwks).and_return({ appid: 'unknown-app' })
      allow(Legion::Data::Model::DigitalWorker).to receive(:first).and_return(nil)
    end

    it 'returns 404' do
      post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(404)
    end
  end

  context 'when worker not active' do
    before do
      paused_worker = double('worker', worker_id: 'wkr-2', lifecycle_state: 'paused',
                                       owner_msid: 'o@uhg.com', entra_app_id: 'app-x')
      allow(Legion::Crypt::JWT).to receive(:verify_with_jwks).and_return({ appid: 'app-x' })
      allow(Legion::Data::Model::DigitalWorker).to receive(:first).and_return(paused_worker)
    end

    it 'returns 403' do
      post '/api/auth/worker-token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(403)
    end
  end

  describe 'AuthWorker.resolve_entra_settings' do
    let(:identity_entra) { { tenant_id: 'identity-tenant', client_id: 'identity-api' } }
    let(:rbac_entra) { { tenant_id: 'rbac-tenant', client_id: 'rbac-api' } }

    it 'prefers identity.entra over rbac.entra' do
      expect(Legion::API::Routes::AuthWorker.resolve_entra_settings).to eq(identity_entra)
    end

    context 'when identity.entra is absent' do
      let(:identity_entra) { nil }

      it 'falls back to rbac.entra' do
        expect(Legion::API::Routes::AuthWorker.resolve_entra_settings).to eq(rbac_entra)
      end
    end
  end
end
