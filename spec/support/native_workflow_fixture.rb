# frozen_string_literal: true

require 'sequel'
require 'tmpdir'
require 'fileutils'

module NativeWorkflowFixture
  def build_native_workflow_database
    @workflow_directory = Dir.mktmpdir('native-workflow-')
    @workflow_db = Sequel.sqlite(File.join(@workflow_directory, 'graph.sqlite'), max_connections: 4, timeout: 5000)
    @workflow_db.create_table(:extensions) do
      primary_key :id
      String :name
      String :namespace
      String :exchange
      TrueClass :active, default: true
    end
    @workflow_db.create_table(:runners) do
      primary_key :id
      Integer :extension_id
      String :name
      String :namespace
      String :queue
      TrueClass :active, default: true
    end
    @workflow_db.create_table(:functions) do
      primary_key :id
      Integer :runner_id
      String :name
      String :args
      TrueClass :active, default: true
      TrueClass :remote_invocable, default: true
    end
    @workflow_db.create_table(:chains) do
      primary_key :id
      String :name, null: false
      TrueClass :active, default: true
      DateTime :created
      DateTime :updated
    end
    @workflow_db.create_table(:relationships) do
      primary_key :id
      Integer :chain_id
      Integer :trigger_id
      Integer :action_id
      String :name
      String :conditions, text: true
      String :transformation, text: true
      String :engine
      String :options, text: true
      String :status, default: 'active'
      String :relationship_type, default: 'chain'
      Integer :delay, default: 0
      TrueClass :allow_new_chains, default: false
      TrueClass :active, default: true
      TrueClass :debug, default: false
      DateTime :created
      DateTime :updated
      check(Sequel.lit("name IS NULL OR name != 'storage-failure'"))
    end
    @workflow_db.create_table(:tasks) do
      primary_key :id
      Integer :function_id
      Integer :relationship_id
      Integer :parent_id
      Integer :master_id
      String :tenant_id
      String :status, default: 'task.queued'
      String :payload, text: true
      String :function_args, text: true
      String :idempotency_key
      DateTime :cancelled_at
    end
    { Extension: :extensions, Runner: :runners, Function: :functions, Chain: :chains, Relationship: :relationships, Task: :tasks }.each do |name, table|
      stub_const("Legion::Data::Model::#{name}", Class.new(Sequel::Model(@workflow_db[table])))
    end
    %w[source target].each do |name|
      extension = Legion::Data::Model::Extension.create(name: name, namespace: "Native::#{name.capitalize}")
      runner = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'jobs', namespace: "Native::#{name.capitalize}::Jobs")
      Legion::Data::Model::Function.create(runner_id: runner.id, name: name == 'source' ? 'start' : 'finish')
    end
  end

  def close_native_workflow_database
    @workflow_db&.disconnect
    FileUtils.remove_entry(@workflow_directory) if @workflow_directory && File.directory?(@workflow_directory)
  end

  def native_workflow_definition(**changes)
    { name: 'native-workflow', relationships: [
      { name: 'handoff', trigger: { extension: 'source', runner: 'jobs', function: 'start' },
        action: { extension: 'target', runner: 'jobs', function: 'finish' }, allow_new_chains: false }
    ] }.merge(changes)
  end
end
