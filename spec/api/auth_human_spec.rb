# frozen_string_literal: true

require_relative 'api_spec_helper'
require 'legion/api/token'
require 'legion/rbac/entra_claims_mapper'

RSpec.describe 'Human Auth Flow' do
  include Rack::Test::Methods

  def app
    Legion::API
  end

  before(:all) { ApiSpecSetup.configure_settings }

  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:entra_settings) do
    {
      tenant_id:     'tenant-1',
      client_id:     'legion-web-app',
      client_secret: 'test-secret',
      redirect_uri:  'http://localhost:4567/api/auth/callback',
      role_map:      Legion::Rbac::EntraClaimsMapper::DEFAULT_ROLE_MAP,
      group_map:     {},
      default_role:  'worker'
    }
  end

  before do
    allow(Legion::API::Routes::AuthHuman).to receive(:resolve_entra_settings).and_return(entra_settings)
    allow(Legion::API::Token).to receive(:signing_key).and_return(SecureRandom.hex(32))
  end

  def signed_token_for(token_audience)
    ::JWT.encode(
      { oid: 'user-oid', name: 'Jane Doe', tid: 'tenant-1', roles: ['Legion.Supervisor'], groups: [],
        iss: 'https://login.microsoftonline.com/tenant-1/v2.0', aud: token_audience, exp: Time.now.to_i + 300 },
      signing_key, 'RS256', { kid: 'human-spec-key' }
    )
  end

  it 'reports malformed token responses without retaining parser input, causes or credentials' do
    response = Net::HTTPOK.new('1.1', '200', 'OK')
    allow(response).to receive(:body).and_return('{"private-response":')
    allow(Net::HTTP).to receive(:post_form).and_return(response)

    expect(Legion::API::Routes::AuthHuman).to receive(:handle_exception) do |failure, **context|
      expect(failure).to be_a(Legion::Exception::PrivateError)
      expect(failure.error_class).to eq('Legion::JSON::ParseError')
      expect(failure.cause).to be_nil
      expect(failure.backtrace).not_to be_empty
      expect(failure.instance_variable_defined?(:@data)).to be(false)
      expect(failure.full_message).not_to include('private-response', 'private-code')
      expect(context).to include(level: :warn, operation: :exchange_code)
    end
    expect(Legion::API::Routes::AuthHuman.exchange_code(entra: entra_settings, code: 'private-code')).to be_nil
  end

  it 'accepts the existing two positional exchange arguments' do
    response = Net::HTTPOK.new('1.1', '200', 'OK')
    allow(response).to receive(:body).and_return('{"accepted":true}')
    allow(Net::HTTP).to receive(:post_form).and_return(response)

    expect(Legion::API::Routes::AuthHuman.exchange_code(entra_settings, 'fixture')).to eq(accepted: true)
    expect(Net::HTTP).to have_received(:post_form).with(anything, hash_including('code' => 'fixture')).once
  end

  describe 'GET /api/auth/authorize' do
    before do
      allow(Legion::Crypt::JWT).to receive(:issue).and_return('state-token')
    end

    it 'redirects to Entra authorization endpoint' do
      get '/api/auth/authorize'
      expect(last_response.status).to eq(302)
      location = last_response.headers['Location']
      expect(location).to include('login.microsoftonline.com/tenant-1/oauth2/v2.0/authorize')
      expect(location).to include('client_id=legion-web-app')
      expect(location).to include('response_type=code')
    end
  end

  describe 'GET /api/auth/callback' do
    before do
      allow(Legion::Crypt::JWT).to receive(:verify).and_return({ nonce: 'x', purpose: 'oauth_state' })
      allow(Legion::API::Routes::AuthHuman).to receive(:exchange_code)
        .and_return({ id_token: signed_token_for(entra_settings[:client_id]), access_token: 'entra-at' })
      allow(Legion::Crypt::JwksClient).to receive(:find_key)
        .with('https://login.microsoftonline.com/tenant-1/discovery/v2.0/keys', 'human-spec-key')
        .and_return(signing_key.public_key)
      allow(Legion::API::Token).to receive(:issue_human_token).and_return('legion-human-jwt')
    end

    it 'exchanges code and returns Legion JWT in JSON mode' do
      get '/api/auth/callback', { code: 'auth-code', state: 'state-token' },
          'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:access_token]).to eq('legion-human-jwt')
      expect(body[:data][:roles]).to eq(['supervisor'])
    end

    it 'returns 400 when code is missing' do
      get '/api/auth/callback', { state: 'state-token' }, 'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(400)
    end

    it 'returns 400 without reflecting or logging private authorization details' do
      allow(Legion::Logging).to receive(:warn)
      get '/api/auth/callback', { error: 'access_denied', error_description: 'private-auth-detail' },
          'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(400)
      expect(last_response.body).not_to include('private-auth-detail')
      expect(Legion::Logging).not_to have_received(:warn).with(/private-auth-detail/)
    end

    it 'validates CSRF state token' do
      allow(Legion::Crypt::JWT).to receive(:verify).with('bad-state', verification_key: Legion::API::Token.signing_key)
                                                   .and_raise(Legion::Crypt::JWT::Error, 'invalid')
      get '/api/auth/callback', { code: 'auth-code', state: 'bad-state' },
          'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(400)
    end

    it 'requires an OAuth state token before exchanging the code' do
      expect(Legion::API::Routes::AuthHuman).not_to receive(:exchange_code)
      get '/api/auth/callback', { code: 'auth-code' }, 'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(400)
      expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('invalid_state')
    end

    it 'does not accept a human login token as the state token' do
      allow(Legion::Crypt::JWT).to receive(:verify).and_return(scope: 'human', sub: 'user')
      expect(Legion::API::Routes::AuthHuman).not_to receive(:exchange_code)
      get '/api/auth/callback', { code: 'auth-code', state: 'login-token' }, 'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(400)
    end

    it 'retains the verified tenant for subject scoping' do
      expect(Legion::API::Token).to receive(:issue_human_token).with(
        hash_including(msid: 'user-oid', tenant_id: 'tenant-1', human_verified: true)
      ).and_return('legion-human-jwt')
      get '/api/auth/callback', { code: 'auth-code', state: 'state-token' }, 'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(200)
    end

    it 'redirects in browser mode' do
      get '/api/auth/callback', { code: 'auth-code', state: 'state-token' },
          'HTTP_ACCEPT' => 'text/html'
      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('access_token=legion-human-jwt')
    end

    context 'with a token for another receiving application' do
      before do
        allow(Legion::API::Routes::AuthHuman).to receive(:exchange_code)
          .and_return({ id_token: signed_token_for('other-human-api'), access_token: 'entra-at' })
      end

      it 'returns 401 from the actual Crypt audience verifier' do
        get '/api/auth/callback', { code: 'auth-code', state: 'state-token' },
            'HTTP_ACCEPT' => 'application/json'

        expect(last_response.status).to eq(401)
        expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('invalid_id_token')
      end
    end

    context 'with no receiving audience configured' do
      let(:entra_settings) { super().merge(client_id: nil) }

      it 'returns a controlled configuration failure before verification' do
        expect(Legion::Crypt::JWT).not_to receive(:verify_with_jwks)
        get '/api/auth/callback', { code: 'auth-code', state: 'state-token' },
            'HTTP_ACCEPT' => 'application/json'

        expect(last_response.status).to eq(500)
        expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('entra_not_configured')
      end
    end
  end
end
