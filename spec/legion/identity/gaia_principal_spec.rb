# frozen_string_literal: true

require 'spec_helper'
require 'rack/mock'
require 'legion/api'
require 'legion/crypt'
require 'legion/identity/request'
require 'legion/identity/middleware'

RSpec.describe 'Request identity for GAIA' do
  let(:signing_key) { SecureRandom.hex(32) }
  let(:claims) { { sub: 'person-a', name: 'Shared.Name', iss: 'legion', tid: 'tenant-a', exp: Time.now.to_i + 300, scope: 'human' } }

  def resolve(auth:, source: 'jwt', **)
    env = { 'PATH_INFO' => '/v1/responses', 'legion.auth' => auth, 'legion.auth_method' => source }
    Legion::Identity::Middleware.new(->(_e) { [200, {}, []] }).call(env)
    Legion::Identity::Request.from_env(env)
  end

  def partner_key(request:, **)
    request.to_caller_hash.dig(:requested_by, :principal_id)
  end

  it 'binds private state to the verified subject while preserving audit and display fields' do
    person = resolve(auth: claims)
    expect(person.to_caller_hash[:requested_by]).to include(
      id: 'person-a', type: :human, credential: :jwt, identity: 'shared-name'
    )
    expect(partner_key(request: person)).to match(/\Ahuman:[0-9a-f]{64}\z/)
    renamed = resolve(auth: claims.merge(name: 'Other.Name', exp: Time.now.to_i + 900, jti: 'rotated'))
    expect(partner_key(request: renamed)).to eq(partner_key(request: person))
    expect(partner_key(request: resolve(auth: claims.merge(sub: 'person-b')))).not_to eq(partner_key(request: person))
    expect(partner_key(request: resolve(auth: claims.merge(tid: 'tenant-b')))).not_to eq(partner_key(request: person))
    expect(partner_key(request: resolve(auth: claims.merge(iss: 'other')))).not_to eq(partner_key(request: person))
  end

  it 'carries the existing human principal independent of credentials' do
    principal = Legion::Identity::Request.new(principal_id: 'person', canonical_name: 'alias', kind: :human)
    expect(partner_key(request: principal)).to eq('person')
    expect(partner_key(request: resolve(auth: claims, source: 'api_key'))).to be_nil
    [{ worker_id: 'worker' }, { scope: 'worker' }, { kind: 'machine' }, { idtyp: 'app' },
     { human_verified: false }, { owner_msid: 'person' }, { act: { sub: 'delegate' } }].each do |fields|
      expect(partner_key(request: resolve(auth: claims.merge(fields)))).to be_nil
    end
  end

  it 'distinguishes Kerberos realms and normalizes the two Kerberos mapping forms' do
    first = resolve(auth: { sub: 'user@A.EXAMPLE' }, source: 'kerberos')
    second = resolve(auth: { sub: 'user', ad_fqdn: 'a.example', scope: 'human' }, source: 'kerberos')
    other = resolve(auth: { sub: 'user@B.EXAMPLE' }, source: 'kerberos')
    expect(partner_key(request: first)).to eq(partner_key(request: second))
    expect(partner_key(request: first)).not_to eq(partner_key(request: other))
  end

  describe 'service middleware order' do
    before do
      allow(Legion::Crypt).to receive(:cluster_secret).and_return(signing_key)
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:crypt).and_return(jwt: Legion::Crypt::Settings.jwt)
    end

    def host_request(headers: {}, enabled: true, bind: '127.0.0.1', **)
      stack = []
      allow(Legion::API).to receive(:use) { |middleware, **args| stack << [middleware, args] }
      settings = { bind: bind, auth: { enabled: enabled, api_keys: { test: { sub: 'shared' } } } }
      Legion::Service.mount_api_identity(api_settings: settings)
      app = stack.reverse_each.reduce(->(_env) { [200, {}, []] }) do |inner, (middleware, args)|
        middleware.new(inner, **args)
      end
      env = Rack::MockRequest.env_for('/v1/responses', headers)
      [app.call(env).first, Legion::Identity::Request.from_env(env)]
    end

    it 'carries the existing process identity through the caller hash with API auth disabled' do
      allow(Legion::Identity::Process).to receive(:kind).and_return(:human)
      allow(Legion::Identity::Process).to receive(:canonical_name).and_return('local-reader')
      allow(Legion::Identity::Process).to receive(:source).and_return(:system)
      %w[localhost 127.0.0.1 ::1].each do |host|
        status, principal = host_request(enabled: false, bind: host, headers: { 'HTTP_X_USER' => 'other' })
        expect(status).to eq(200)
        expect(partner_key(request: principal)).to eq('system:local-reader')
        expect(principal.to_caller_hash[:requested_by]).to include(id: 'system:local-reader', type: :human)
      end
    end

    it 'keeps a service, a worker or an unnamed process out of individual history' do
      [[:service, 'background'], [:worker, 'job'], [:human, 'anonymous'], [:human, 'system'], [:human, ' ']].each do |kind, name|
        allow(Legion::Identity::Process).to receive(:kind).and_return(kind)
        allow(Legion::Identity::Process).to receive(:canonical_name).and_return(name)
        _, principal = host_request(enabled: false)
        expect(partner_key(request: principal)).to be_nil
      end
    end

    it 'does not lend a process identity to remote clients even in lite mode' do
      allow(Legion::Mode).to receive(:current).and_return(:lite)
      allow(Legion::Identity::Process).to receive(:kind).and_return(:human)
      allow(Legion::Identity::Process).to receive(:canonical_name).and_return('local-reader')
      _, principal = host_request(enabled: false, bind: '0.0.0.0')
      expect(partner_key(request: principal)).to be_nil
    end

    it 'rejects a malformed authentication flag before mounting an unauthenticated stack' do
      expect(Legion::API).not_to receive(:use)
      [nil, 'enabled', { enabled: 'true' }, { enabled: 1 }].each do |invalid|
        expect do
          Legion::Service.mount_api_identity(api_settings: { bind: '127.0.0.1', auth: invalid })
        end.to raise_error(Legion::Settings::ValidationError, /auth.enabled/)
      end
    end

    it 'accepts a real signed human JWT only when authentication is enabled' do
      token = Legion::API::Token.issue_human_token(msid: 'person-a', name: 'Shared.Name', tenant_id: 'tenant-a')
      headers = { 'HTTP_AUTHORIZATION' => "Bearer #{token}" }
      status, request = host_request(headers: headers)
      expect(status).to eq(200)
      expect(partner_key(request: request)).to eq(partner_key(request: resolve(auth: claims)))
      status, fallback = host_request(headers: headers, enabled: false)
      expect(status).to eq(200)
      expect(fallback.source).not_to eq(:jwt)
    end

    it 'authenticates workers and API keys without borrowing the owner’s history' do
      worker = Legion::API::Token.issue_worker_token(worker_id: 'worker', owner_msid: 'person-a')
      status, request = host_request(headers: { 'HTTP_AUTHORIZATION' => "Bearer #{worker}" })
      expect(status).to eq(200)
      expect(request.principal_id).to eq('worker')
      expect(partner_key(request: request)).to be_nil
      status, request = host_request(headers: { 'HTTP_X_API_KEY' => 'test' })
      expect(status).to eq(200)
      expect(partner_key(request: request)).to be_nil
    end

    it 'does not accept a login state, missing or invalid token as authentication' do
      state = Legion::Crypt::JWT.issue({ purpose: 'oauth_state', nonce: SecureRandom.hex(8) }, signing_key: signing_key)
      expect(host_request).to eq([401, nil])
      expect(host_request(headers: { 'HTTP_AUTHORIZATION' => 'Bearer invalid' })).to eq([401, nil])
      expect(host_request(headers: { 'HTTP_AUTHORIZATION' => "Bearer #{state}" })).to eq([401, nil])
    end

    it 'redacts the keys of the configured API credentials map' do
      helper = Object.new.extend(Legion::API::Helpers)
      input = { auth: { enabled: true, api_keys: { test: { sub: 'shared' } } } }
      redacted = helper.redact_hash(hash: input)
      expect(helper.redact_hash(input)).to eq(redacted)
      expect(redacted.dig(:auth, :api_keys)).to eq('[REDACTED]')
    end
  end
end
