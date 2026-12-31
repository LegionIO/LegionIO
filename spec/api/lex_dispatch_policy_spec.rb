# frozen_string_literal: true

require_relative 'api_spec_helper'
require 'legion/extensions/builders/routes'
require 'legion/extensions/definitions'

RSpec.describe 'Extension HTTP invocation policy' do
  include Rack::Test::Methods

  def app
    Legion::API
  end

  before(:all) { ApiSpecSetup.configure_settings }

  before do
    Legion::API.router.clear!
    allow(Legion::Ingress).to receive(:run).and_return(
      { success: true, status: 'task.completed', result: { completed: true } }
    )
  end

  policies = [
    { name: 'permits an unrestricted runner', status: 200 },
    { name: 'holds a declared managed remote route before sync or async publication', remote: true, status: 503,
      definition: { entry_binding: { required: true, chain_name: 'selected', scope_kind: :application } } },
    { name: 'denies an extension-level prohibition', extension: false, status: 403 },
    { name: 'honors a runner prohibition over its extension', runner: false, extension: true, status: 403 },
    { name: 'honors a runner allowance over its extension', runner: true, extension: false, status: 200 },
    { name: 'honors extension settings over a runner allowance', runner: true, settings: { remote_invocable: false }, status: 403 },
    { name: 'honors extension settings over a runner prohibition', runner: false, settings: { remote_invocable: true }, status: 200 },
    { name: 'honors a per-runner prohibition over extension settings', status: 403,
      settings: { remote_invocable: true, runners: { fetcher: { remote_invocable: false } } } },
    { name: 'honors a per-runner allowance over extension settings', runner: false, status: 200,
      settings: { remote_invocable: false, runners: { fetcher: { remote_invocable: true } } } },
    { name: 'ignores a superclass singleton policy', inherited: true, extension: true, status: 200 },
    { name: 'honors an extended runner policy', extended: true, extension: true, status: 403 },
    { name: 'never overrides a function prohibition with settings', definition: { remote_invocable: false }, status: 403,
      settings: { remote_invocable: true, runners: { fetcher: { remote_invocable: true } } } },
    { name: 'uses the nested extension settings path', settings_path: %i[policy spec], status: 403,
      settings: { remote_invocable: true }, nested_settings: { remote_invocable: false } }
  ]

  %i[cold hot].each do |load_order|
    context "with #{load_order}-loaded routes" do
      policies.each do |policy|
        it policy.fetch(:name) do
          extension = Module.new do
            extend Legion::Extensions::Builder::Routes
            extend Legion::Extensions::Helpers::Logger

            def self.extension_name = 'policy_spec'
            def self.lex_class = self
            def self.amqp_prefix = 'lex.policy.spec'
          end
          stub_const('Legion::Extensions::PolicySpec', extension)
          extension.define_singleton_method(:settings_path) { policy[:settings_path] }
          extension.define_singleton_method(:remote_invocable?) { policy[:extension] } if policy.key?(:extension)

          parent = Class.new
          parent.define_singleton_method(:remote_invocable?) { false } if policy[:inherited]
          runner = Class.new(parent) do
            extend Legion::Extensions::Definitions

            def fetch(**)
              { completed: true }
            end
          end
          runner.define_singleton_method(:remote_invocable?) { policy[:runner] } if policy.key?(:runner)
          runner.extend(Module.new { def remote_invocable? = false }) if policy[:extended]
          runner.definition(:fetch, **policy.fetch(:definition, {}))
          stub_const('Legion::Extensions::PolicySpec::Runners::Fetcher', runner)
          extension.instance_variable_set(:@runners, {
                                            fetcher: {
                                              runner_name: 'fetcher', runner_module: runner,
                                              runner_class: 'Legion::Extensions::PolicySpec::Runners::Fetcher'
                                            }
                                          })

          allow(Legion::Settings).to receive(:dig).and_call_original
          allow(Legion::Settings).to receive(:dig).with(:extensions, :policy_spec).and_return(policy.fetch(:settings, {}))
          allow(Legion::Settings).to receive(:dig).with(:extensions, *policy[:settings_path]).and_return(policy[:nested_settings]) if policy[:settings_path]

          if load_order == :cold
            api = Legion::API
            hide_const('Legion::API')
            extension.build_routes
            stub_const('Legion::API', api)
            allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([extension])
            Legion::Service.allocate.send(:register_extension_routes_with_api_router)
          else
            extension.build_routes
          end

          if policy[:remote]
            allow(Legion::API::Routes::LexDispatch).to receive(:extension_loaded_locally?).and_return(false)
            expect(Legion::API::SyncDispatch).not_to receive(:dispatch)
            expect(Legion::API::Routes::LexDispatch).not_to receive(:dispatch_async_amqp)
          end

          post '/api/extensions/policy_spec/runners/fetcher/fetch', Legion::JSON.dump({}),
               'CONTENT_TYPE' => 'application/json'

          expect(last_response.status).to eq(policy.fetch(:status))
          if policy.fetch(:status) == 403
            expect(Legion::Ingress).not_to have_received(:run)
            expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq(403)
          elsif policy.fetch(:status) == 503
            expect(Legion::Ingress).not_to have_received(:run)
            expect(Legion::JSON.load(last_response.body).dig(:error, :reason)).to eq('managed_admission_unavailable')
          else
            expect(Legion::JSON.load(last_response.body)[:result]).to eq(completed: true)
          end
        end
      end
    end
  end
end
