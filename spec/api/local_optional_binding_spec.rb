# frozen_string_literal: true

require_relative 'api_spec_helper'

RSpec.describe 'optional local entry-binding declarations' do
  include Rack::Test::Methods

  def app = Legion::API

  before(:all) { ApiSpecSetup.configure_settings }

  before do
    @owner = Module.new do
      def self.resolve_origin(**)
        { success: false, reason: :origin_unavailable }
      end
    end
    allow(Legion::Runner).to receive(:declared_entry_binding).and_return(
      required: false, chain_name: 'owner-local', scope_kind: :owner, origin_resolver: @owner
    )
  end

  it 'keeps an optional declaration unbound for a normal local operation without exposing its binding' do
    received = nil
    allow(Legion::Ingress).to receive(:run) do |**kwargs|
      received = kwargs
      { success: true, status: 'task.completed', result: { accepted: true }, task_id: 17 }
    end

    post '/api/tasks', Legion::JSON.dump(runner_class: 'OptionalBoundRunner', function: 'submit', local_operation: true, value: 'safe'),
         'CONTENT_TYPE' => 'application/json'

    expect(last_response.status).to eq(201)
    expect(received).to include(source: 'api', local_operation: true, runner_class: 'OptionalBoundRunner', function: :submit)
    expect(received[:payload]).to eq(value: 'safe')
    expect(received[:payload]).not_to have_key(:entry_binding)
  end

  it 'refuses a caller-supplied binding even when the registered declaration is optional' do
    expect(Legion::Ingress).not_to receive(:run)

    post '/api/tasks', Legion::JSON.dump(
      runner_class: 'OptionalBoundRunner', function: 'submit', local_operation: true, entry_binding: { chain_id: 9 }
    ), 'CONTENT_TYPE' => 'application/json'

    expect(last_response.status).to eq(422)
    expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('invalid_task_metadata')
  end

  it 'keeps a required declaration unavailable through the local API path' do
    allow(Legion::Runner).to receive(:declared_entry_binding).and_return(
      required: true, chain_name: 'owner-local', scope_kind: :owner, origin_resolver: @owner
    )
    expect(Legion::Ingress).not_to receive(:run)

    post '/api/tasks', Legion::JSON.dump(runner_class: 'OptionalBoundRunner', function: 'submit', local_operation: true),
         'CONTENT_TYPE' => 'application/json'

    expect(last_response.status).to eq(422)
    expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('invalid_task_metadata')
  end
end
