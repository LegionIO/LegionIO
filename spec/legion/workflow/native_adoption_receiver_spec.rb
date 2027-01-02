# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'sequel'
require 'sequel/extensions/migration'
require 'tmpdir'

RSpec.describe 'native workflow adoption and Synapse observation' do
  it 'keeps a legacy edge and task ID while refusing parent-only delivery credit' do
    Dir.mktmpdir('native-adoption-', File.expand_path('../../../tmp', __dir__)) do |directory|
      database = File.join(directory, 'shared.sqlite3')
      config = File.join(directory, 'settings')
      Dir.mkdir(config)
      File.write(File.join(config, 'data.json'), Legion::JSON.dump({ data: { adapter: 'sqlite', creds: { database: database },
                                                                          tenant_id: 'one', local: { enabled: false } } }))
      Sequel.sqlite(database, keep_reference: false) do |db|
        data = File.join(Gem.loaded_specs.fetch('legion-data').full_gem_path, 'lib/legion/data/migrations')
        synapse = File.join(Gem.loaded_specs.fetch('lex-synapse').full_gem_path, 'lib/legion/extensions/synapse/data/migrations')
        Sequel::Migrator.run(db, data)
        Sequel::Migrator.run(db, synapse, table: :schema_synapse)
      end

      script = <<~RUBY
        require 'legion/cli/connection'
        require 'legion/workflow/manifest'
        require 'legion/workflow/loader'
        Legion::CLI::Connection.config_dir = ARGV.fetch(0)
        Legion::CLI::Connection.with_shared_data(read_only: false) do
          require 'legion/extensions/synapse/data/models/synapse'
          require 'legion/extensions/synapse/data/models/synapse_signal'
          require 'legion/extensions/synapse/helpers/relationship_wrapper'
          require 'legion/extensions/synapse/integration'
          Legion::Data::Models.bind_model(model: Legion::Extensions::Synapse::Data::Model::Synapse)
          Legion::Data::Models.bind_model(model: Legion::Extensions::Synapse::Data::Model::SynapseSignal)

          source_owner = Legion::Data::Model::Extension.insert(name: 'agentic_executive',
                                                                namespace: 'Legion::Extensions::Agentic::Executive')
          source_runner = Legion::Data::Model::Runner.insert(extension_id: source_owner, name: 'goals',
                                                              namespace: 'Legion::Extensions::Agentic::Executive::Runners::Goals')
          source = Legion::Data::Model::Function.insert(runner_id: source_runner, name: 'advance', remote_invocable: false)
          target_owner = Legion::Data::Model::Extension.insert(name: 'synapse', namespace: 'Legion::Extensions::Synapse',
                                                                exchange: 'lex.synapse')
          target_runner = Legion::Data::Model::Runner.insert(extension_id: target_owner, name: 'gaia_report',
                                                              namespace: 'Legion::Extensions::Synapse::Runners::GaiaReport',
                                                              routing_key: 'lex.synapse.runners.gaia_report')
          target = Legion::Data::Model::Function.insert(runner_id: target_runner, name: 'review_workflow', remote_invocable: true)
          chain = Legion::Data::Model::Chain.create(name: 'native-review', active: false)
          condition = Legion::JSON.dump({ all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }] })
          legacy = Legion::Data::Model::Relationship.create(name: 'gaia.workflow.review', trigger_id: source, action_id: target,
                                                             relationship_type: 'synapse_review', allow_new_chains: true,
                                                             conditions: condition, delay: 0, active: false, status: 'inactive', debug: false,
                                                             options: Legion::JSON.dump({ after_task_id: 0 }))
          history = Legion::Data::Model::Task.create(function_id: target, relationship_id: legacy.id, tenant_id: 'one',
                                                     status: 'task.completed')
          parent = Legion::Data::Model::Task.create(function_id: source, tenant_id: 'one', status: 'task.completed',
                                                    results: Legion::JSON.dump({ success: true, status: 'ready' }))
          definition = { name: chain[:name], chain_id: chain.id, tenant_id: 'one', active: true,
                         relationships: [{ relationship_id: legacy.id, name: legacy[:name],
                                           trigger: { extension: 'agentic_executive', runner: 'goals', function: 'advance', function_id: source },
                                           action: { extension: 'synapse', runner: 'gaia_report', function: 'review_workflow', function_id: target },
                                           conditions: legacy[:conditions], transformation: legacy[:transformation], engine: legacy[:engine],
                                           delay: legacy[:delay], debug: legacy[:debug], relationship_type: 'chain',
                                           allow_new_chains: false, active: true, status: 'active',
                                           options: { after_task_id: parent.id, tenant_id: 'one' } }] }
          loader = Legion::Workflow::Loader.new
          prior = loader.status(chain[:name], chain_id: chain.id)[:revision]
          manifest = Legion::Workflow::Manifest.new(definition: definition)
          preview = loader.preview(manifest: manifest, expected_revision: prior, activate: true)
          installed = loader.install(manifest, expected_revision: prior, activate: true)
          enrolled = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.enroll(relationship_id: legacy.id,
                                                                                       install_receipt: installed)
          # Host Runner still holds managed entry work before invocation, and
          # Tasker has not persisted a bound child or signal for this parent.
          outcome = Legion::Extensions::Synapse::Integration.record_outcome(task_id: parent.id, outcome: :success,
                                                                            runner_class: 'Legion::Extensions::Synapse::Runners::GaiaReport',
                                                                            function: 'review_workflow', status: 'task.completed')
          repeated = Legion::Extensions::Synapse::Integration.record_outcome(task_id: parent.id, outcome: :success,
                                                                             runner_class: 'Legion::Extensions::Synapse::Runners::GaiaReport',
                                                                             function: 'review_workflow', status: 'task.completed')
          puts Legion::JSON.dump({ preview: preview[:success], installed: installed[:success], enrolled: enrolled[:success],
                                  enrollment_reason: enrolled[:reason],
                                  relationship_id: legacy.refresh.id, chain_id: legacy[:chain_id], history_id: history.refresh[:relationship_id],
                                  rules: legacy[:conditions], cutoff: Legion::JSON.load(legacy[:options])[:after_task_id],
                                  first_credit: outcome[:recorded], repeated_credit: repeated[:recorded],
                                  signal_count: Legion::Extensions::Synapse::Data::Model::SynapseSignal.count })
        end
      RUBY
      env = { 'HOME' => directory, 'TMPDIR' => directory, 'LEGION_SETTINGS_DIRS' => config, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      library = File.expand_path('../../../lib', __dir__)
      out, err, status = Open3.capture3(env, RbConfig.ruby, '-I', library, '-e', script, config, chdir: directory)
      expect(status.exitstatus).to eq(0), err
      result = Legion::JSON.load(out.lines.last)
      expect(result).to include(preview: true, installed: true, first_credit: 0, repeated_credit: 0, signal_count: 0)
      synapse_version = Gem.loaded_specs.fetch('lex-synapse').version
      if synapse_version == Gem::Version.new('0.4.58')
        # The qualified Step 01 input retains the legacy nil-chain route shape.
        expect(result).to include(enrolled: false, enrollment_reason: 'invalid_review')
      else
        expect(synapse_version).to be >= Gem::Version.new('0.4.61')
        expect(result).to include(enrolled: true)
      end
      expect(result[:relationship_id]).to eq(result[:history_id])
      expect(result[:chain_id]).to be_a(Integer)
      expect(result[:cutoff]).to be >= 2
      expect(result[:rules]).to eq(Legion::JSON.dump({ all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }] }))
    end
  end
end
