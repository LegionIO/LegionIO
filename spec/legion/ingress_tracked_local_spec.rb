# frozen_string_literal: true

require 'spec_helper'
require 'legion/ingress'
require 'legion/extensions'
require 'legion/extensions/definitions'
require 'legion/runner'

RSpec.describe 'Ingress tracked local operations' do
  let(:database) { Sequel.sqlite }
  let(:runner) do
    stub_const('TrackedLocalOperationRunner', Module.new do
      extend Legion::Extensions::Definitions

      definition :execute, outputs: { success: { type: :boolean, persist: true }, value: { type: :string, persist: true } }

      def self.remote_invocable? = false

      def self.execute(value:, **)
        { success: true, value: value, context: Legion::Context.current_task_context }
      end
    end)
  end
  let(:extension) do
    runner_module = runner
    stub_const('TrackedLocalOperationExtension', Module.new).tap do |component|
      component.define_singleton_method(:runners) do
        {
          tracked_local: {
            runner_module: runner_module,
            runner_class:  runner_module.name,
            class_methods: { execute: { args: [] } }
          }
        }
      end
    end
  end

  around do |example|
    Legion::Settings.with_overlay(data:      { connected: true, adapter: 'sqlite', creds: { database: 'tracked-local' } },
                                  transport: Legion::Service::Settings.transport) { example.run }
  ensure
    database.disconnect
  end

  before do
    database.create_table(:tasks) do
      primary_key :id
      String :status
      String :payload, text: true
      String :function_args, text: true
      String :results, text: true
      Integer :function_id
      String :tenant_id
      Integer :parent_id
      Integer :master_id
      Integer :relationship_id
      DateTime :cancelled_at
      String :execution_token
      String :attempt_id
    end
    database.create_table(:runners) do
      primary_key :id
      Integer :extension_id
      String :name
      String :namespace
      TrueClass :active, default: true
    end
    database.create_table(:functions) do
      primary_key :id
      Integer :runner_id
      String :name
      TrueClass :active, default: true
      TrueClass :remote_invocable, default: true
    end
    database.create_table(:extensions) do
      primary_key :id
      String :name
      String :namespace
      TrueClass :active, default: true
    end
    stub_const('Legion::Data::Model::Task', Class.new(Sequel::Model(database)) { set_dataset :tasks })
    stub_const('Legion::Data::Model::Runner', Class.new(Sequel::Model(database)) { set_dataset :runners })
    stub_const('Legion::Data::Model::Function', Class.new(Sequel::Model(database)) { set_dataset :functions })
    stub_const('Legion::Data::Model::Extension', Class.new(Sequel::Model(database)) { set_dataset :extensions })
    Legion::Data::Model::Extension.insert(id: 7, name: 'tracked_local', namespace: extension.name)
    Legion::Data::Model::Runner.create(extension_id: 7, name: 'tracked_local', namespace: runner.name)
    Legion::Data::Model::Function.create(runner_id: Legion::Data::Model::Runner.first.id, name: 'execute', remote_invocable: false)
    allow(Legion::Extensions).to receive(:local_tasks).and_return([])
    allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([extension])
    allow(Legion::Identity::Process).to receive_messages(resolved?: true, persistent?: true, kind: :human,
                                                         source: :provider, db_principal_id: 41)
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Audit).to receive(:record)
  end

  it 'persists a loaded local-only runner that has no generated local actor without fleet lineage' do
    expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)

    result = Legion::Ingress.run(
      payload: { value: 'local-only' }, runner_class: runner.name, function: 'execute', source: 'api', local_operation: true
    )

    task = Legion::Data::Model::Task[result.fetch(:task_id)]
    expect(result).to include(success: true, status: 'task.completed', task_id: task.id)
    expect(task.values).to include(status: 'task.completed', tenant_id: nil, parent_id: nil, master_id: nil, relationship_id: nil)
    expect(Legion::JSON.load(task[:function_args])).to include(value: 'local-only')
    expect(Legion::JSON.load(task[:results])).to eq(success: true, value: 'local-only')
    expect(result.dig(:result, :context)).to include(principal_type: :human, principal_source: :process, operation_owner: :process)
    expect(result.dig(:result, :context)[:principal_id]).to start_with('process:')
    expect(result.dig(:result, :context)[:function_id]).to eq(task[:function_id])
    expect(result.dig(:result, :context)).not_to have_key(:principal_authenticated)
  end

  it 'retains a verified authenticated owner without carrying a tenant into the local task' do
    verified = {
      principal_id:               'human:owner-key',
      principal_type:             :human,
      originating_principal_id:   'human:owner-key',
      originating_principal_type: :human,
      principal_source:           :jwt,
      principal_authenticated:    true,
      tenant_id:                  'fleet-tenant'
    }

    result = Legion::Ingress.run(
      payload: { value: 'authenticated-local' }, runner_class: runner.name, function: 'execute', source: 'api',
      local_operation: true, verified_request_context: verified
    )

    task = Legion::Data::Model::Task[result.fetch(:task_id)]
    expect(result.dig(:result, :context)).to include(verified.except(:tenant_id))
    expect(result.dig(:result, :context)).not_to have_key(:tenant_id)
    expect(result.dig(:result, :context)).not_to have_key(:operation_owner)
    expect(task[:tenant_id]).to be_nil
    expect(Legion::JSON.load(task[:function_args])).not_to have_key(:tenant_id)
  end

  it 'refuses unresolved, fallback, or nonhuman process owners before task creation' do
    [
      { resolved?: false },
      { persistent?: false },
      { kind: :service },
      { source: :system },
      { db_principal_id: nil }
    ].each do |override|
      allow(Legion::Identity::Process).to receive_messages(
        { resolved?: true, persistent?: true, kind: :human, source: :provider, db_principal_id: 41 }.merge(override)
      )
      result = Legion::Ingress.run(
        payload: {}, runner_class: runner.name, function: 'execute', source: 'api', local_operation: true
      )
      expect(result).to include(success: false, status: 'task.blocked', error: include(code: 'operation_owner_unavailable'))
      expect(Legion::Data::Model::Task.count).to eq(0)
    end
  end

  it 'keeps ordinary API local-only invocation blocked without the explicit operation' do
    result = Legion::Ingress.run(payload: {}, runner_class: runner.name, function: 'execute', source: 'api')

    expect(result).to include(success: false, status: 'task.blocked', error: include(code: 'local_only'))
    expect(Legion::Data::Model::Task.count).to eq(0)
  end

  it 'runs a fleet-eligible registered runner locally only when explicitly selected' do
    runner.define_singleton_method(:remote_invocable?) { true }
    Legion::Data::Model::Function.first.update(remote_invocable: true)

    result = Legion::Ingress.run(
      payload: { value: 'fleet-eligible-local' }, runner_class: runner.name, function: 'execute', source: 'api', local_operation: true
    )

    task = Legion::Data::Model::Task[result.fetch(:task_id)]
    expect(result).to include(success: true, status: 'task.completed', task_id: task.id)
    expect(task.values).to include(tenant_id: nil, parent_id: nil, master_id: nil, relationship_id: nil)
    expect(result.dig(:result, :context)[:function_id]).to eq(task[:function_id])
  end

  it 'uses the server-resolved Function ID instead of a caller payload value' do
    result = Legion::Ingress.run(
      payload: { value: 'immutable-destination', function_id: 999 }, runner_class: runner.name, function: 'execute',
      source: 'api', local_operation: true
    )

    task = Legion::Data::Model::Task[result.fetch(:task_id)]
    expect(result.dig(:result, :context)[:function_id]).to eq(task[:function_id])
    expect(result.dig(:result, :context)[:function_id]).not_to eq(999)
  end

  it 'refuses an unregistered local target before creating a task or invoking the runner' do
    Legion::Data::Model::Function.first.update(active: false)
    expect(runner).not_to receive(:execute)

    result = Legion::Ingress.run(
      payload: { value: 'unregistered' }, runner_class: runner.name, function: 'execute', source: 'api', local_operation: true
    )

    expect(result).to include(success: false, status: 'task.blocked', error: include(code: 'local_operation_unavailable'))
    expect(Legion::Data::Model::Task.count).to eq(0)
  end

  it 'refuses a local-only target that is no longer registered by a loaded extension' do
    allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([])

    result = Legion::Ingress.run(
      payload: {}, runner_class: runner.name, function: 'execute', source: 'api', local_operation: true
    )

    expect(result).to include(success: false, status: 'task.blocked', error: include(code: 'local_operation_unavailable'))
    expect(Legion::Data::Model::Task.count).to eq(0)
  end
end
