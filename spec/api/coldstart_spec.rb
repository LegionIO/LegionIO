# frozen_string_literal: true

require_relative 'api_spec_helper'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/extensions/coldstart'
require 'legion/identity/middleware'

RSpec.describe 'Coldstart owner binding' do
  include Rack::Test::Methods

  def app = Legion::API

  let(:gaia) { Module.new }
  let(:routes) { Module.new }
  let(:identity) { 'human:verified-subject' }
  let(:principal) { Legion::Identity::Request.new(principal_id: identity, canonical_name: 'reader', kind: :human) }
  let(:owner) { '1' * 64 }
  let(:scope) { '2' * 64 }

  before(:all) { ApiSpecSetup.configure_settings }

  before do
    stub_const('Legion::Gaia', gaia)
    stub_const('Legion::Gaia::Routes', routes)
    allow(routes).to receive(:authenticated_identity).and_return(identity)
    allow(gaia).to receive(:started?).and_return(true)
    allow(gaia).to receive(:agent_id).and_return('orchard')
    allow(gaia).to receive(:partner_scope).with(identity: identity, allow_paused: false).and_return(owner)
    allow(gaia).to receive(:bootstrap_scope).with(identity: identity, project: nil, allow_paused: false).and_return(scope)
  end

  def request_binding(**payload)
    post '/api/coldstart/ingest', Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json', 'legion.principal' => principal
  end

  it 'returns only the binding for the verified human and forbids caching' do
    request_binding(approved: true)
    expect(last_response.status).to eq(200)
    expect(last_response.headers['Cache-Control']).to include('private', 'no-store')
    expect(Legion::JSON.load(last_response.body)[:data]).to eq(agent_id: 'orchard', owner: owner, scope: scope)
    expect(last_response.body).not_to include(identity)
  end

  it 'honors only a project bound to the verified host principal' do
    bound = double('Hosted principal', to_caller_hash: { requested_by: { principal_id: identity, type: :human, project: 'garden' } })
    expect(gaia).to receive(:bootstrap_scope).with(identity: identity, project: 'garden', allow_paused: false).and_return(scope)
    post '/api/coldstart/ingest', Legion::JSON.dump({ approved: true }), 'CONTENT_TYPE' => 'application/json', 'legion.principal' => bound
    expect(last_response.status).to eq(200)
    expect(last_response.body).not_to include('garden')
  end

  it 'allows revocation during a pause only within the same scope' do
    expect(gaia).to receive(:partner_scope).with(identity: identity, allow_paused: true).and_return(owner)
    expect(gaia).to receive(:bootstrap_scope).with(identity: identity, project: nil, allow_paused: true).and_return(scope)
    request_binding(revoke: true)
    expect(last_response.status).to eq(200)
    expect(Legion::JSON.load(last_response.body)[:data]).to eq(agent_id: 'orchard', owner: owner, scope: scope)
  end

  it 'refuses file, selector and identity arguments before reading any document' do
    expect(routes).not_to receive(:authenticated_identity)
    expect(Legion::Extensions::Coldstart::Ingest).not_to receive(:new)
    expect(Legion::Extensions::Knowledge::Helpers::ApprovedSources).not_to receive(:approval)
    [{}, { approved: 'true' }, { approved: true, revoke: true }, { path: 'private-selection' },
     *%i[path pattern content agent_id owner identity scope project].map { |key| { approved: true, key => 'private-selection' } }].each do |payload|
      request_binding(**payload)
      expect(last_response.status).to eq(422)
      expect(last_response.body).not_to include('private-selection')
    end
    post '/api/coldstart/ingest?path=private-selection', Legion::JSON.dump({ approved: true }), 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(422)
  end

  it 'fails closed for unavailable services and unverified or blocked people' do
    allow(gaia).to receive(:started?).and_return(false)
    request_binding(approved: true)
    expect(last_response.status).to eq(503)

    allow(gaia).to receive(:started?).and_return(true)
    allow(routes).to receive(:authenticated_identity).and_return(nil)
    request_binding(approved: true)
    expect(last_response.status).to eq(401)

    allow(routes).to receive(:authenticated_identity).and_return(identity)
    allow(gaia).to receive(:bootstrap_scope).and_return(nil)
    request_binding(approved: true)
    expect(last_response.status).to eq(409)
    expect(last_response.body).not_to include(owner)
  end

  it 'reports an unavailable binding when the API boots with GAIA disabled' do
    stub_const('Legion::Gaia', Module.new)
    request_binding(approved: true)
    expect(last_response.status).to eq(503)
    expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('gaia_unavailable')
  end

  it 'keeps operator helpers outside both generic task endpoints and task telemetry' do
    allow(gaia).to receive(:remote_invocable?).and_return(false)
    expect(Legion::Runner).not_to receive(:run)
    expect(Legion::Extensions).not_to receive(:loaded_extension_modules)
    expect(Legion::Events).not_to receive(:emit).with('ingress.received', anything)
    allow(Legion::Rbac).to receive(:authorize_execution!) if defined?(Legion::Rbac)
    {
      'Legion::Gaia'                                            => 'source_approval',
      'Legion::Identity::Middleware'                            => 'system_principal',
      'Legion::TaskOutcomeObserver'                             => 'shutdown',
      'Legion::Extensions::Coldstart::Runners::Coldstart'       => 'begin_imprint',
      'Legion::Extensions::Coldstart::Ingest'                   => 'ingest_file',
      'Legion::Extensions::Knowledge::Helpers::ApprovalFile'    => 'grant!',
      'Legion::Extensions::Knowledge::Helpers::ApprovedSources' => 'approval'
    }.each do |name, method|
      %w[/api/tasks /api/acp/tasks].each do |endpoint|
        payload = { runner_class: name, function: method, path: 'private-selection', input: { path: 'private-selection' } }
        post endpoint, Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(403), "#{endpoint} #{name}.#{method} returned #{last_response.status}"
        expect(last_response.body).not_to include('private-selection')
      end
    end
  end
end
