# frozen_string_literal: true

require_relative 'api_spec_helper'

RSpec.describe 'Routes::ExtensionCatalog' do
  include Rack::Test::Methods

  def app
    Legion::API
  end

  before(:all) { ApiSpecSetup.configure_settings }

  before do
    Legion::Extensions::Catalog.reset!
    Legion::Extensions::Catalog.register('lex-detect', state: :running)
    Legion::Extensions::Catalog.register('lex-node', state: :loaded)
  end

  describe 'GET /api/catalog' do
    it 'returns all catalog entries' do
      get '/api/catalog'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to be_an(Array)
      expect(body[:data].size).to eq(2)
    end
  end

  describe 'GET /api/catalog with loaded and remote runner manifests' do
    it 'combines loaded runtime manifests with one preloaded remote persistence query' do
      loaded_manifest = { search: { class_methods: { execute: {} }, description: 'Loaded search' } }
      allow(Legion::Extensions).to receive(:runner_manifests).and_return('lex-detect' => loaded_manifest)

      function = double(values: { name: 'execute' })
      runner = double(values: { name: 'search', description: 'Remote search' }, functions: [function])
      extension = double(values: { name: 'lex-node' }, runners: [runner])
      dataset = double
      extension_model = double
      allow(extension_model).to receive(:where).with(name: ['lex-node']).and_return(dataset)
      allow(dataset).to receive(:eager).with(runners: :functions).and_return(dataset)
      allow(dataset).to receive(:all).and_return([extension])

      data_mod = Module.new do
        def self.connected?
          true
        end
      end
      model_mod = Module.new
      model_mod.const_set(:Extension, extension_model)
      data_mod.const_set(:Model, model_mod)
      stub_const('Legion::Data', data_mod)

      get '/api/catalog'

      body = Legion::JSON.load(last_response.body)
      manifests = body[:data].to_h { |entry| [entry[:name], entry[:runners]] }
      expect(manifests['lex-detect']).to eq(
        search: { methods: ['execute'], description: 'Loaded search' }
      )
      expect(manifests['lex-node']).to eq(
        search: { methods: ['execute'], description: 'Remote search' }
      )
      expect(extension_model).to have_received(:where).once.with(name: ['lex-node'])
    end
  end

  describe 'GET /api/catalog/:name' do
    it 'returns a single extension manifest' do
      get '/api/catalog/lex-detect'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:name]).to eq('lex-detect')
      expect(body[:data][:state]).to eq('running')
    end

    it 'returns 404 for unknown extension' do
      get '/api/catalog/lex-nonexistent'
      expect(last_response.status).to eq(404)
    end
  end
end
