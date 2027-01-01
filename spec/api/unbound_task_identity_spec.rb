# frozen_string_literal: true

require_relative 'api_spec_helper'

RSpec.describe 'unbound task request identity' do
  include Rack::Test::Methods

  def app = Legion::API

  before(:all) { ApiSpecSetup.configure_settings }

  before do
    allow(Legion::Runner).to receive(:declared_entry_binding).and_return(nil)
  end

  def verified_identity
    Legion::Identity::Request.new(
      principal_id: 'person-one', canonical_name: 'person-one', kind: :human, source: :jwt,
      scope: %w[jwt issuer directory person-one]
    )
  end

  it 'passes authenticated unbound API context separately from caller payload' do
    received = nil
    allow(Legion::Ingress).to receive(:run) do |**kwargs|
      received = kwargs
      { success: true, status: 'task.completed', result: { accepted: true } }
    end
    identity = verified_identity

    post '/api/tasks', Legion::JSON.dump({ runner_class: 'UnboundRunner', function: 'work', value: 'safe' }),
         'CONTENT_TYPE' => 'application/json', 'legion.principal' => identity,
         'legion.auth' => { sub: 'person-one' }, 'legion.auth_method' => 'jwt'

    expected_owner = identity.to_caller_hash.dig(:requested_by, :principal_id)
    expect(last_response.status).to eq(201)
    expect(received).to include(principal_id: expected_owner, principal_type: :human,
                                originating_principal_id: expected_owner, originating_principal_type: :human)
    expect(received[:verified_request_context]).to include(principal_id: expected_owner, principal_source: :jwt,
                                                           principal_authenticated: true)
    expect(received[:payload]).not_to have_key(:principal_id)
  end

  it 'does not attach an owner context to an unverified system request' do
    received = nil
    allow(Legion::Ingress).to receive(:run) do |**kwargs|
      received = kwargs
      { success: true, status: 'task.completed', result: { accepted: true } }
    end
    system_identity = Legion::Identity::Request.new(
      principal_id: 'system:local', canonical_name: 'local', kind: :human, source: :system
    )

    post '/api/tasks', Legion::JSON.dump({ runner_class: 'UnboundRunner', function: 'work' }),
         'CONTENT_TYPE' => 'application/json', 'legion.principal' => system_identity

    expect(last_response.status).to eq(201)
    expect(received).not_to have_key(:principal_id)
    expect(received[:verified_request_context]).to be_nil
  end

  it 'rejects caller-supplied authentication markers before invocation' do
    expect(Legion::Ingress).not_to receive(:run)

    post '/api/tasks', Legion::JSON.dump({ runner_class: 'UnboundRunner', function: 'work', principal_source: 'jwt',
                                           principal_authenticated: true }),
         'CONTENT_TYPE' => 'application/json'

    expect(last_response.status).to eq(422)
    expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('invalid_task_metadata')
  end
end
