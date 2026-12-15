# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
require 'legion/api/helpers'
require 'legion/api/extensions'

RSpec.describe Legion::API::Routes::Extensions do
  include Rack::Test::Methods

  before(:all) do
    Legion::Logging.setup(log_level: 'fatal', level: 'fatal', trace: false)
    Legion::Settings.load(config_dir: File.expand_path('../../..', __dir__))
    loader = Legion::Settings.loader
    loader.settings[:client] = { name: 'test-node', ready: true }
    loader.settings[:data] = {}
    loader.settings[:transport] = {}
    loader.settings[:extensions] = {}
  end

  let(:fake_runner) do
    Module.new do
      def self.name
        'Legion::Extensions::FakeExt::Runners::Things'
      end

      def self.to_s
        name
      end

      define_method(:do_stuff) { |_opts = {}| nil }
      define_method(:do_other) { |_opts = {}| nil }
    end
  end

  let(:fake_extension) do
    runner = fake_runner
    Module.new do
      define_singleton_method(:name) { 'Legion::Extensions::FakeExt' }
      define_singleton_method(:to_s) { name }

      const_set(:VERSION, '1.2.3')

      define_singleton_method(:runner_modules) { [runner] }

      define_singleton_method(:runners) do
        {
          things: {
            runner_module: runner,
            runner_class:  runner.name,
            runner_name:   'things',
            class_methods: {
              do_stuff: { args: [%i[opt opts]] },
              do_other: { args: [%i[opt opts]] }
            }
          }
        }
      end
    end
  end

  before do
    Legion::Extensions::Catalog.reset!
    Legion::Extensions.reset_runtime_handles!
    Legion::Extensions::Catalog.register('lex-fake_ext', state: :running)
    Legion::Extensions::Catalog.transition('lex-fake_ext', :running)
    Legion::Extensions.register_extension_handle('lex-fake_ext',
                                                 state:                    :running,
                                                 active_version:           '1.2.3',
                                                 latest_installed_version: '1.2.4',
                                                 reload_state:             :pending,
                                                 hot_reloadable:           true,
                                                 runners:                  ['things'])

    allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([fake_extension])
  end

  after do
    Legion::Extensions.reset_runtime_handles!
  end

  let(:test_app) do
    Class.new(Sinatra::Base) do
      helpers Legion::API::Helpers

      set :show_exceptions, false
      set :raise_errors, true
      set :host_authorization, permitted: :any

      register Legion::API::Routes::Extensions
    end
  end

  def app
    test_app
  end

  describe 'GET /api/extension_catalog' do
    it 'returns runtime handles as the authoritative loaded extensions' do
      get '/api/extension_catalog'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to be_an(Array)
      entry = body[:data].find { |e| e[:name] == 'lex-fake_ext' }
      expect(entry).to include(
        state:                    'running',
        active_version:           '1.2.3',
        latest_installed_version: '1.2.4',
        reload_state:             'pending',
        pending_reload:           true,
        hot_reloadable:           true
      )
    end

    it 'filters by state when ?state= param given' do
      Legion::Extensions::Catalog.register('lex-stopped', state: :stopped)
      get '/api/extension_catalog?state=running'
      body = Legion::JSON.load(last_response.body)
      names = body[:data].map { |e| e[:name] }
      expect(names).to include('lex-fake_ext')
      expect(names).not_to include('lex-stopped')
    end
  end

  describe 'GET /api/extensions' do
    it 'returns a flat loaded extension summary' do
      get '/api/extensions'

      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to contain_exactly(
        name:    'fakeext',
        module:  'Legion::Extensions::FakeExt',
        version: '1.2.3'
      )
    end
  end

  describe 'GET /api/extensions/tools' do
    let(:extension_words) { %w[redis shared] }
    let(:runner_words) { %w[key shared] }
    let(:function_words) { %w[get shared] }

    let(:keys_runner) do
      runner = Module.new do
        def self.name = 'Legion::Extensions::Redis::Runners::Keys'

        def self.settings
          {
            functions: {
              get_key: {
                desc:    'Get a key',
                options: { properties: { key: { type: 'string' } }, required: ['key'] }
              }
            }
          }
        end

        def self.get_key(key:, **) = { key: key }
      end
      runner.extend(Legion::Extensions::Definitions)
      runner.definition(:get_key, trigger_words: function_words)
      words = runner_words
      runner.define_singleton_method(:trigger_words) { words }
      runner
    end

    let(:redis_extension) do
      runner = keys_runner
      words = extension_words
      Module.new do
        def self.name = 'Legion::Extensions::Redis'
        def self.lex_name = 'redis'
        def self.mcp_tools? = true
        def self.mcp_tools_deferred? = false
        def self.sticky_tools? = false
        define_singleton_method(:trigger_words) { words }
        define_singleton_method(:runner_modules) { [runner] }
      end
    end

    let(:sql_runner) do
      runner = Module.new do
        def self.name = 'Legion::Extensions::Data::Runners::Sql'

        def self.settings
          {
            functions: {
              run_query: {
                desc:    'Run a query',
                options: { properties: { query: { type: 'string' } } }
              }
            }
          }
        end

        def self.trigger_words = []
        def self.run_query(query:, **) = { query: query }
      end
      runner.extend(Legion::Extensions::Definitions)
      runner.definition(:run_query, trigger_words: [])
      runner
    end

    let(:data_extension) do
      runner = sql_runner
      Module.new do
        def self.name = 'Legion::Extensions::Data'
        def self.lex_name = 'data'
        def self.mcp_tools? = true
        def self.mcp_tools_deferred? = true
        def self.sticky_tools? = false
        def self.trigger_words = []
        define_singleton_method(:runner_modules) { [runner] }
      end
    end

    before do
      Legion::Tools::Registry.clear
      Legion::Settings::Extensions.reset!
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([redis_extension, data_extension])
      Legion::Tools::Discovery.discover_and_register
    end

    after do
      Legion::Tools::Registry.clear
      Legion::Settings::Extensions.reset!
    end

    it 'publishes scoped and effective triggers without changing discovered tool metadata' do
      get '/api/extensions/tools'

      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      entry = body[:data][:tools].find { |tool| tool[:name] == 'legion-redis-keys-get_key' }
      expect(entry).to eq(
        name:            'legion-redis-keys-get_key',
        description:     'Get a key',
        extension:       'lex-redis',
        runner:          'keys',
        deferred:        false,
        trigger_sources: {
          extension: %w[redis shared],
          runner:    %w[key shared],
          function:  %w[get shared],
          declared:  []
        },
        trigger_words:   %w[redis shared key get],
        source:          'tools_discovery',
        sticky:          false
      )
      registered = Legion::Settings::Extensions.find_tool(entry[:name])
      tool_class = Legion::Tools::Registry.all_tools.find { |tool| tool.tool_name == entry[:name] }
      expect(registered).to include(
        function:     'get_key',
        tool_class:   tool_class,
        input_schema: { type: 'object', properties: { key: { type: 'string' } }, required: ['key'] }
      )
      expect(tool_class.input_schema).to eq(registered[:input_schema])
      expect(tool_class.trigger_sources).to eq(entry[:trigger_sources])
      expect(tool_class.trigger_words).to eq(entry[:trigger_words])
    end

    it 'publishes explicit empty provenance without changing deferred tool metadata' do
      get '/api/extensions/tools'

      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      entry = body[:data][:tools].find { |tool| tool[:name] == 'legion-data-sql-run_query' }
      expect(entry).to eq(
        name:            'legion-data-sql-run_query',
        description:     'Run a query',
        extension:       'lex-data',
        runner:          'sql',
        deferred:        true,
        trigger_sources: { extension: [], runner: [], function: [], declared: [] },
        trigger_words:   [],
        source:          'tools_discovery',
        sticky:          false
      )
      registered = Legion::Settings::Extensions.find_tool(entry[:name])
      tool_class = Legion::Tools::Registry.all_tools.find { |tool| tool.tool_name == entry[:name] }
      expect(registered).to include(
        function:     'run_query',
        tool_class:   tool_class,
        input_schema: { type: 'object', properties: { query: { type: 'string' } } }
      )
      expect(tool_class.input_schema).to eq(registered[:input_schema])
      expect(tool_class.trigger_sources).to eq(entry[:trigger_sources])
      expect(tool_class.trigger_words).to eq([])
    end

    it 'keeps triggered filtering based on nonempty effective trigger_words' do
      get '/api/extensions/tools?triggered=true'

      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:tools].map { |tool| tool[:name] }).to eq(['legion-redis-keys-get_key'])
      expect(body[:data][:tools].first[:trigger_words]).to eq(%w[redis shared key get])
    end

    context 'when only inherited terms are populated' do
      let(:function_words) { [] }

      it 'includes inherited triggers even without function triggers' do
        get '/api/extensions/tools?triggered=true'

        body = Legion::JSON.load(last_response.body)
        expect(body[:data][:tools].map { |tool| tool[:name] }).to eq(['legion-redis-keys-get_key'])
        expect(body[:data][:tools].first[:trigger_words]).to eq(%w[redis shared key])
        expect(body[:data][:tools].first[:trigger_sources][:function]).to eq([])
      end
    end

    context 'when only function terms are populated' do
      let(:extension_words) { [] }
      let(:runner_words) { [] }

      it 'includes function triggers even without inherited triggers' do
        get '/api/extensions/tools?triggered=true'

        body = Legion::JSON.load(last_response.body)
        expect(body[:data][:tools].map { |tool| tool[:name] }).to eq(['legion-redis-keys-get_key'])
        expect(body[:data][:tools].first[:trigger_words]).to eq(%w[get shared])
        expect(body[:data][:tools].first[:trigger_sources]).to include(extension: [], runner: [])
      end
    end

    it 'returns 200 with serialized tools (regression: helpers are class methods, not instance)' do
      get '/api/extensions/tools'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:total]).to eq(2)
      expect(body[:data][:tools].map { |t| t[:name] }).to contain_exactly('legion-redis-keys-get_key', 'legion-data-sql-run_query')
    end

    it 'filters by ?extension= param' do
      get '/api/extensions/tools?extension=lex-redis'
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:tools].map { |t| t[:name] }).to contain_exactly('legion-redis-keys-get_key')
    end

    it 'filters by ?runner= param' do
      get '/api/extensions/tools?runner=keys'
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:tools].map { |t| t[:name] }).to contain_exactly('legion-redis-keys-get_key')
    end

    it 'filters by ?deferred= param' do
      get '/api/extensions/tools?deferred=true'
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:tools].map { |t| t[:name] }).to contain_exactly('legion-data-sql-run_query')
    end
  end

  describe 'GET /api/extension_catalog/available' do
    it 'returns the full ecosystem list' do
      get '/api/extension_catalog/available'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to be_an(Array)
      expect(body[:data].length).to be > 100
      expect(body[:data].first).to have_key(:name)
      expect(body[:data].first).to have_key(:category)
    end

    it 'filters by ?category= param' do
      get '/api/extension_catalog/available?category=ai'
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to all(include(category: 'ai'))
    end
  end

  describe 'GET /api/extension_catalog/:name' do
    it 'returns extension detail' do
      get '/api/extension_catalog/lex-fake_ext'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:name]).to eq('lex-fake_ext')
      expect(body[:data][:state]).to eq('running')
      expect(body[:data][:active_version]).to eq('1.2.3')
      expect(body[:data][:pending_reload]).to be true
      expect(body[:data][:runners]).to be_an(Array)
    end

    it 'returns 404 for unknown extension' do
      get '/api/extension_catalog/lex-nonexistent'
      expect(last_response.status).to eq(404)
    end
  end

  describe 'GET /api/extension_catalog/:name/runners' do
    it 'returns runners for the extension' do
      get '/api/extension_catalog/lex-fake_ext/runners'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to be_an(Array)
      expect(body[:data].first[:name]).to eq('things')
    end
  end

  describe 'GET /api/extension_catalog/:name/runners/:runner_name' do
    it 'returns runner detail with functions' do
      get '/api/extension_catalog/lex-fake_ext/runners/things'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:name]).to eq('things')
      expect(body[:data][:functions]).to include('do_stuff', 'do_other')
    end

    it 'returns 404 for unknown runner' do
      get '/api/extension_catalog/lex-fake_ext/runners/nonexistent'
      expect(last_response.status).to eq(404)
    end
  end

  describe 'GET /api/extension_catalog/:name/runners/:runner_name/functions' do
    it 'returns function list' do
      get '/api/extension_catalog/lex-fake_ext/runners/things/functions'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data]).to be_an(Array)
      expect(body[:data].map { |f| f[:name] }).to include('do_stuff', 'do_other')
    end
  end

  describe 'GET /api/extension_catalog/:name/runners/:runner_name/functions/:function_name' do
    it 'returns function detail' do
      get '/api/extension_catalog/lex-fake_ext/runners/things/functions/do_stuff'
      expect(last_response.status).to eq(200)
      body = Legion::JSON.load(last_response.body)
      expect(body[:data][:name]).to eq('do_stuff')
    end

    it 'returns 404 for unknown function' do
      get '/api/extension_catalog/lex-fake_ext/runners/things/functions/nonexistent'
      expect(last_response.status).to eq(404)
    end
  end

  describe 'POST /api/extension_catalog/:name/runners/:runner_name/functions/:function_name/invoke outcomes' do
    [
      ['task.completed', true, 201],
      ['task.failed', false, 422],
      ['task.blocked', false, 403],
      ['task.exception', false, 500],
      ['timeout', false, 504]
    ].each do |status, success, http_status|
      it "returns HTTP #{http_status} with the #{status} outcome" do
        allow(Legion::Ingress).to receive(:run).and_return(
          { success: success, status: status, result: nil }
        )

        post '/api/extension_catalog/lex-fake_ext/runners/things/functions/do_stuff/invoke',
             '{}', 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(http_status)
        expect(Legion::JSON.load(last_response.body)[:data]).to include(success: success, status: status)
      end
    end

    it 'preserves a numeric execution error status' do
      allow(Legion::Ingress).to receive(:run).and_return(
        { success: false, status: 'task.failed', error: { code: 503, message: 'backend unavailable' } }
      )

      post '/api/extension_catalog/lex-fake_ext/runners/things/functions/do_stuff/invoke',
           '{}', 'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(503)
      expect(Legion::JSON.load(last_response.body)[:data][:error]).to include(code: 503, message: 'backend unavailable')
    end

    it 'reports a runner-body NameError as an execution error' do
      allow(Legion::Ingress).to receive(:run).and_raise(NameError, 'body constant missing')

      post '/api/extension_catalog/lex-fake_ext/runners/things/functions/do_stuff/invoke',
           '{}', 'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(500)
      expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('execution_error')
    end
  end
end
