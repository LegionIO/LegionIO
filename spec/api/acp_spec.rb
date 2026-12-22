# frozen_string_literal: true

require_relative 'api_spec_helper'

RSpec.describe 'ACP API routes' do
  include Rack::Test::Methods

  def app
    Legion::API
  end

  before(:all) { ApiSpecSetup.configure_settings }

  describe 'live Mesh discovery' do
    before { stub_const('Legion::Extensions::Mesh::Helpers::Registry', Class.new) }

    it 'queries the shared registry for each card and drops departed capabilities' do
      registry = double('Mesh registry')
      allow(Legion::Extensions::Mesh::Helpers::Registry).to receive(:instance).and_return(registry)
      allow(registry).to receive(:live_capabilities).and_return(%i[planning review], [:review])
      [%w[planning review], %w[review]].each do |capabilities|
        get '/.well-known/agent.json'
        expect(Legion::JSON.load(last_response.body)[:capabilities]).to eq(capabilities)
      end
    end

    it 'withholds capabilities if the optional registry has no live view' do
      allow(Legion::Extensions::Mesh::Helpers::Registry).to receive(:instance).and_return(Object.new)
      get '/.well-known/agent.json'
      expect(Legion::JSON.load(last_response.body)[:capabilities]).to eq([])
    end

    { peers: ['find_agents', { capability: nil, list: true }], status: ['mesh_status', {}] }.each do |path, (function, payload)|
      it "reads the current #{path} without creating a task or caching a departed peer" do
        expect(Legion::Ingress).to receive(:run).with(
          runner_class: 'Legion::Extensions::Mesh::Runners::Mesh', function: function, source: :api,
          payload: payload, generate_task: false, check_subtask: false
        ).twice.and_return({ result: { online: 1 } }, { result: { online: 0 } })

        [1, 0].each do |count|
          get "/api/mesh/#{path}"
          expect(Legion::JSON.load(last_response.body).dig(:data, :result, :online)).to eq(count)
        end
      end
    end
  end

  describe 'GET /.well-known/agent.json' do
    it 'returns an agent card' do
      get '/.well-known/agent.json'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:name]).to be_a(String)
      expect(body[:protocol]).to eq('acp/1.0')
    end
  end

  describe 'POST /api/acp/tasks' do
    it 'accepts a task and returns 202' do
      allow(Legion::Ingress).to receive(:run).and_return({ task_id: 1, success: true })
      post '/api/acp/tasks', Legion::JSON.dump({ input: { text: 'test' } }),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(202)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:status]).to eq('queued')
    end
  end

  describe 'GET /api/acp/tasks/:id' do
    it 'returns 404 for unknown task' do
      get '/api/acp/tasks/99999'
      expect(last_response.status).to eq(404)
    end
  end
end
