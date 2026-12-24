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

  describe 'host project selection' do
    let(:name) { 'orchard' }
    let(:record) { { name: name, principal_id: partner_key(request: resolve(auth: claims)), project: 'Vivero norte' } }
    let(:records) { [record] }
    let(:received) { [] }
    let(:inner) do
      lambda { |env|
        received << Legion::Identity::Request.from_env(env).to_caller_hash.fetch(:requested_by)
        [200, {}.freeze, ['ok']]
      }
    end
    let(:app) { Legion::Identity::Middleware.new(inner, bind: '127.0.0.1') }

    def selection(name:, context: claims, method: 'jwt', route: '/v1/responses', **)
      env = Rack::MockRequest.env_for(route, 'legion.auth' => context, 'legion.auth_method' => method)
      env['HTTP_X_LEGION_PROJECT'] = name unless name.nil?
      app.call(env)
    end

    before do
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:api).and_return(project_bindings: records)
    end

    it 'carries the same host project on client requests and owner reads without changing the owner key' do
      %w[/v1/responses /v1/messages /v1/chat/completions /api/gaia/goals /api/coldstart/ingest].each do |path|
        status, headers = selection(name: name, route: path)
        expect(status).to eq(200)
        expect(headers.fetch('x-legion-project')).to eq(name)
        expect(received.last).to eq(resolve(auth: claims).to_caller_hash.fetch(:requested_by).merge(project: record[:project]))
      end
      expect(selection(name: nil, context: claims.merge(project: 'untrusted'))[1]).not_to have_key('x-legion-project')
      expect(received.last).not_to have_key(:project)
    end

    it 'keeps a selected project off the cached local principal' do
      allow(Legion::Identity::Process).to receive_messages(canonical_name: 'reader', kind: :human, source: :system)
      records.replace([record.merge(principal_id: 'system:reader')])
      [nil, name, nil, name].each do |chosen|
        expect(selection(name: chosen, context: nil, method: nil).first).to eq(200)
        expect(received.last[:principal_id]).to eq('system:reader')
        expect(received.last[:project]).to eq(chosen && record[:project])
      end
      records.clear
      expect(selection(name: name, context: nil, method: nil).first).to eq(403)
      expect(received.length).to eq(4)
    end

    it 'refuses unknown and ambiguous bindings before dispatch' do
      ['', ' ', 'other', 'orchard,garden', 'Orchard', "orchard\n"].each do |value|
        expect(selection(name: value).first).to eq(403)
      end
      records << record.merge(project: 'another')
      status, headers, body = selection(name: name)
      expect(status).to eq(403)
      expect(headers).not_to have_key('x-legion-project')
      expect(body.join).not_to include(record[:project])
      [nil, '', ' ', 'unknown', false, [:bad]].each do |invalid|
        records.replace([record.merge(project: invalid)])
        expect(selection(name: name).first).to eq(403)
      end
      expect(received).to be_empty
    end

    it 'uses the existing verified owner scope even for identical display names' do
      [{ iss: 'another' }, { tid: 'tenant-b' }, { sub: 'other' }, { worker_id: 'worker-1' },
       { kind: :service }, { scope: 'worker' }, { sub: nil }].each do |variant|
        expect(selection(name: name, context: claims.merge(variant)).first).to eq(403)
      end
      expect(selection(name: name, method: 'kerberos').first).to eq(403)
      expect(selection(name: name, method: 'api_key').first).to eq(403)
      expect(received).to be_empty
      expect(selection(name: name, context: claims.merge(name: 'renamed')).first).to eq(200)
      expect(received.last).to include(project: record[:project], identity: 'renamed')
    end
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
