# frozen_string_literal: true

require_relative 'api_spec_helper'
require 'legion/api/token'
require 'legion/rbac/entra_claims_mapper'

RSpec.describe 'Auth API' do
  include Rack::Test::Methods

  def app
    Legion::API
  end

  before(:all) { ApiSpecSetup.configure_settings }

  let(:audience) { 'legion-api' }

  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }

  let(:signed_token) do
    ::JWT.encode(
      { oid: 'user-oid', name: 'Jane Doe', tid: 'tenant-1', roles: ['Legion.Supervisor'], groups: [],
        iss: 'https://login.microsoftonline.com/tenant-1/v2.0', aud: audience, exp: Time.now.to_i + 300 },
      signing_key, 'RS256', { kid: 'auth-spec-key' }
    )
  end

  let(:valid_body) do
    {
      grant_type:    'urn:ietf:params:oauth:grant-type:token-exchange',
      subject_token: signed_token
    }
  end

  def signed_token_for(token_audience)
    ::JWT.encode(
      { oid: 'user-oid', name: 'Jane Doe', tid: 'tenant-1', roles: ['Legion.Supervisor'], groups: [],
        iss: 'https://login.microsoftonline.com/tenant-1/v2.0', aud: token_audience, exp: Time.now.to_i + 300 },
      signing_key, 'RS256', { kid: 'auth-spec-key' }
    )
  end

  let(:rbac_entra_settings) do
    {
      tenant_id:    'tenant-1',
      client_id:    audience,
      role_map:     Legion::Rbac::EntraClaimsMapper::DEFAULT_ROLE_MAP,
      group_map:    {},
      default_role: 'worker'
    }
  end

  before do
    allow(Legion::Settings).to receive(:[]).and_call_original
    rbac_hash = { entra: rbac_entra_settings }
    allow(Legion::Settings).to receive(:[]).with(:rbac).and_return(rbac_hash)
  end

  describe 'POST /api/auth/token' do
    context 'with valid Entra token' do
      before do
        allow(Legion::Crypt::JwksClient).to receive(:find_key)
          .with('https://login.microsoftonline.com/tenant-1/discovery/v2.0/keys', 'auth-spec-key')
          .and_return(signing_key.public_key)
        allow(Legion::API::Token).to receive(:issue_human_token).and_return('legion-jwt-123')
      end

      it 'returns a Legion access token' do
        post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(200)
        body = Legion::JSON.load(last_response.body)
        expect(body[:data][:access_token]).to eq('legion-jwt-123')
        expect(body[:data][:token_type]).to eq('Bearer')
        expect(body[:data][:roles]).to eq(['supervisor'])
      end

      it 'retains mapped roles without claiming a delegated human from a roles-only token' do
        expect(Legion::API::Token).to receive(:issue_human_token).with(
          hash_including(msid: 'user-oid', roles: ['supervisor'], tenant_id: 'tenant-1', human_verified: false)
        ).and_return('legion-jwt-123')
        post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      end

      it 'carries a human assertion only from a delegated access token' do
        allow(Legion::Crypt::JWT).to receive(:verify_with_jwks).and_return(oid: 'person-1', scp: 'access', tid: 'tenant-1')
        expect(Legion::API::Token).to receive(:issue_human_token).with(
          hash_including(msid: 'person-1', tenant_id: 'tenant-1', human_verified: true)
        ).and_return('legion-jwt-123')
        post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(200)
      end
    end

    context 'with a token for another receiving application' do
      let(:valid_body) { super().merge(subject_token: signed_token_for('other-api')) }

      before do
        allow(Legion::Crypt::JwksClient).to receive(:find_key).and_return(signing_key.public_key)
      end

      it 'returns 401 without trusting the token audience' do
        post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(401)
        expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('invalid_token')
      end
    end

    context 'with expired Entra token' do
      before do
        allow(Legion::Crypt::JWT).to receive(:verify_with_jwks)
          .and_raise(Legion::Crypt::JWT::ExpiredTokenError, 'token has expired')
      end

      it 'returns 401' do
        post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(401)
        body = Legion::JSON.load(last_response.body)
        expect(body[:error][:code]).to eq('token_expired')
      end
    end

    context 'with invalid grant_type' do
      it 'returns 400' do
        body = valid_body.merge(grant_type: 'authorization_code')
        post '/api/auth/token', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(400)
      end
    end

    it 'keeps human credential validation details out of error responses and diagnostics' do
      allow(Legion::Logging).to receive(:warn)
      allow(Legion::Crypt::JWT).to receive(:verify_with_jwks).and_raise(Legion::Crypt::JWT::InvalidTokenError, 'private-verifier-detail')
      post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(401)
      expect(last_response.body).not_to include('private-verifier-detail')
      expect(Legion::Logging).not_to have_received(:warn).with(/private-verifier-detail/)
    end

    context 'with missing subject_token' do
      it 'returns 400' do
        body = valid_body.except(:subject_token)
        post '/api/auth/token', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(400)
      end
    end

    context 'with no tenant configured' do
      let(:rbac_entra_settings) { { tenant_id: nil } }

      before do
        allow(Legion::Crypt::JWT).to receive(:verify_with_jwks)
      end

      it 'returns 500' do
        post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(500)
      end
    end
    context 'with no receiving audience configured' do
      let(:rbac_entra_settings) { { tenant_id: 'tenant-1', client_id: nil } }

      it 'returns a controlled configuration failure before verification' do
        expect(Legion::Crypt::JWT).not_to receive(:verify_with_jwks)
        post '/api/auth/token', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(500)
        expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('entra_audience_not_configured')
      end
    end
  end
end
