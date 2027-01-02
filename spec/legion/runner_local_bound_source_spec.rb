# frozen_string_literal: true

require 'spec_helper'
require 'legion/runner/status'

RSpec.describe Legion::Runner::Status, '.local_bound_source_context' do
  let(:database) { Sequel.sqlite }
  let(:binding) do
    {
      chain_id:         chain.id,
      chain_name:       chain[:name],
      root_function_id: function.id,
      scope_kind:       'project',
      scope_ref:        'local-root-1',
      tenant_id:        'tenant-a',
      graph_revision:   'a' * 64
    }
  end
  let(:extension) { Legion::Data::Model::Extension.create(name: 'local', active: true) }
  let(:runner) do
    Legion::Data::Model::Runner.create(extension_id: extension.id, namespace: 'LocalBoundSourceRunner', active: true)
  end
  let(:function) do
    Legion::Data::Model::Function.create(runner_id: runner.id, name: 'produce', active: true, remote_invocable: false)
  end
  let(:child_runner) do
    Legion::Data::Model::Runner.create(extension_id: extension.id, namespace: 'LocalBoundChildRunner', active: true)
  end
  let(:child_function) do
    Legion::Data::Model::Function.create(runner_id: child_runner.id, name: 'consume', active: true, remote_invocable: true)
  end
  let(:grandchild_runner) do
    Legion::Data::Model::Runner.create(extension_id: extension.id, namespace: 'LocalBoundGrandchildRunner', active: true)
  end
  let(:grandchild_function) do
    Legion::Data::Model::Function.create(runner_id: grandchild_runner.id, name: 'finalize', active: true, remote_invocable: true)
  end
  let(:chain) { Legion::Data::Model::Chain.create(name: 'local-bound', active: true) }
  let(:local_owner) do
    { principal_id: 'process:local-owner', principal_type: :human, principal_source: :process, operation_owner: :process }
  end
  let(:task) do
    Legion::Data::Model::Task.create(
      status:        'task.queued',
      function_id:   function.id,
      tenant_id:     'tenant-a',
      function_args: Legion::JSON.dump({ value: 'source' }),
      payload:       Legion::JSON.dump(
        message_type:    'dynamic',
        options:         {
          local_operation: true, function_id: function.id, tenant_id: 'tenant-a', chain_id: chain.id, args: { value: 'source' }
        }.merge(local_owner),
        entry_binding:   binding,
        target_revision: 'b' * 64
      )
    )
  end

  around do |example|
    Legion::Settings.with_overlay(data: { connected: true, adapter: 'sqlite', creds: { database: 'local-bound-source' } }) { example.run }
  ensure
    database.disconnect
  end

  before do
    database.create_table(:extensions) do
      primary_key :id
      String :name
      TrueClass :active, default: true
    end
    database.create_table(:runners) do
      primary_key :id
      Integer :extension_id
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
    database.create_table(:chains) do
      primary_key :id
      String :name
      TrueClass :active, default: true
    end
    database.create_table(:tasks) do
      primary_key :id
      String :status
      Integer :function_id
      String :tenant_id
      Integer :parent_id
      Integer :master_id
      Integer :relationship_id
      String :payload, text: true
      String :function_args, text: true
    end
    database.create_table(:relationships) do
      primary_key :id
      Integer :chain_id
      Integer :trigger_id
      Integer :action_id
      String :name
      String :conditions, text: true
      String :transformation
      String :engine
      Integer :delay, default: 0
      TrueClass :allow_new_chains, default: false
      TrueClass :active, default: true
      String :status, default: 'active'
      String :relationship_type, default: 'chain'
      String :options, text: true
      TrueClass :debug, default: false
    end

    extension_model = Class.new(Sequel::Model(database)) { set_dataset :extensions }
    runner_model = Class.new(Sequel::Model(database)) do
      set_dataset :runners
      many_to_one :extension, class: extension_model
    end
    function_model = Class.new(Sequel::Model(database)) do
      set_dataset :functions
      many_to_one :runner, class: runner_model
    end
    stub_const('Legion::Data::Model::Extension', extension_model)
    stub_const('Legion::Data::Model::Runner', runner_model)
    stub_const('Legion::Data::Model::Function', function_model)
    stub_const('Legion::Data::Model::Chain', Class.new(Sequel::Model(database)) { set_dataset :chains })
    stub_const('Legion::Data::Model::Task', Class.new(Sequel::Model(database)) { set_dataset :tasks })
    stub_const('Legion::Data::Model::Relationship', Class.new(Sequel::Model(database)) { set_dataset :relationships })
  end

  it 'reopens only the exact active local bound root context' do
    context = described_class.local_bound_source_context(task_id: task.id, args: { value: 'source' })

    expect(context).to include(
      task_id:         task.id,
      function_id:     function.id,
      function:        'produce',
      runner_class:    'LocalBoundSourceRunner',
      tenant_id:       'tenant-a',
      chain_id:        chain.id,
      local_operation: true,
      entry_binding:   binding
    )
    expect(context).to include(local_owner)
  end

  it 'refuses changed input and an inactive source, but allows a fleet-capable root with persisted local placement' do
    expect(described_class.local_bound_source_context(task_id: task.id, args: { value: 'other' })).to be_nil

    function.update(active: false)
    expect(described_class.local_bound_source_context(task_id: task.id, args: { value: 'source' })).to be_nil

    function.update(active: true, remote_invocable: true)
    expect(described_class.local_bound_source_context(task_id: task.id, args: { value: 'source' })).to include(function_id: function.id)
  end

  it 'refuses a bound root when its persisted local placement marker is absent' do
    payload = Legion::JSON.load(task[:payload])
    task.update(payload: Legion::JSON.dump(payload.merge(options: payload.fetch(:options).except(:local_operation))))

    expect(described_class.local_bound_source_context(task_id: task.id, args: { value: 'source' })).to be_nil
  end

  it 'reopens a Tasker-persisted local relationship child without accepting queue routing metadata' do
    parent = Legion::Data::Model::Task.create(
      status:        'task.completed',
      function_id:   function.id,
      tenant_id:     'tenant-a',
      function_args: Legion::JSON.dump({ value: 'source' }),
      payload:       Legion::JSON.dump(
        message_type:    'dynamic',
        options:         {
          local_operation: true, function_id: function.id, tenant_id: 'tenant-a', chain_id: chain.id, args: { value: 'source' }
        }.merge(local_owner),
        entry_binding:   binding,
        target_revision: 'b' * 64
      )
    )
    relationship = Legion::Data::Model::Relationship.create(
      chain_id: chain.id, trigger_id: function.id, action_id: child_function.id, name: 'local-child'
    )
    snapshot = relationship.values.slice(
      :id, :chain_id, :trigger_id, :action_id, :name, :conditions, :transformation, :engine, :delay,
      :allow_new_chains, :active, :status, :relationship_type, :options, :debug
    )
    args = { value: 'child' }
    options = {
      local_operation:    true,
      function_id:        child_function.id,
      function:           'consume',
      runner_class:       'LocalBoundChildRunner',
      tenant_id:          'tenant-a',
      chain_id:           chain.id,
      parent_id:          parent.id,
      master_id:          parent.id,
      relationship_id:    relationship.id,
      args:               args,
      exchange:           nil,
      routing_key:        nil,
      runner_routing_key: nil
    }.merge(local_owner)
    child = Legion::Data::Model::Task.create(
      status:          'task.queued',
      function_id:     child_function.id,
      tenant_id:       'tenant-a',
      parent_id:       parent.id,
      master_id:       parent.id,
      relationship_id: relationship.id,
      function_args:   Legion::JSON.dump(args),
      payload:         Legion::JSON.dump(
        message_type:          'local',
        entry_binding:         binding,
        relationship_snapshot: snapshot,
        target_revision:       'b' * 64,
        child_index:           0,
        options:               options
      )
    )

    expect(described_class.local_bound_child_context(task_id: child.id, args: args)).to include(
      task_id: child.id, function_id: child_function.id, function: 'consume', runner_class: 'LocalBoundChildRunner',
      parent_id: parent.id, master_id: parent.id, relationship_id: relationship.id, local_operation: true, entry_binding: binding
    )
    expect(described_class.local_bound_child_context(task_id: child.id, args: args)).to include(local_owner)
  end

  it 'validates a later local hop against its persisted master root' do
    root = Legion::Data::Model::Task.create(
      status:        'task.completed',
      function_id:   function.id,
      tenant_id:     'tenant-a',
      function_args: Legion::JSON.dump({ value: 'source' }),
      payload:       Legion::JSON.dump(
        message_type:    'dynamic',
        options:         {
          local_operation: true, function_id: function.id, tenant_id: 'tenant-a', chain_id: chain.id, args: { value: 'source' }
        }.merge(local_owner),
        entry_binding:   binding,
        target_revision: 'b' * 64
      )
    )
    first_edge = Legion::Data::Model::Relationship.create(
      chain_id: chain.id, trigger_id: function.id, action_id: child_function.id, name: 'first-local-child'
    )
    parent_args = { value: 'child' }
    parent = Legion::Data::Model::Task.create(
      status:          'task.completed',
      function_id:     child_function.id,
      tenant_id:       'tenant-a',
      parent_id:       root.id,
      master_id:       root.id,
      relationship_id: first_edge.id,
      function_args:   Legion::JSON.dump(parent_args),
      payload:         Legion::JSON.dump(
        message_type:          'local',
        entry_binding:         binding,
        relationship_snapshot: first_edge.values.slice(
          :id, :chain_id, :trigger_id, :action_id, :name, :conditions, :transformation, :engine, :delay,
          :allow_new_chains, :active, :status, :relationship_type, :options, :debug
        ),
        target_revision:       'c' * 64,
        child_index:           0,
        options:               {
          local_operation: true,
          function_id:     child_function.id,
          function:        'consume',
          runner_class:    'LocalBoundChildRunner',
          tenant_id:       'tenant-a',
          chain_id:        chain.id,
          parent_id:       root.id,
          master_id:       root.id,
          relationship_id: first_edge.id,
          args:            parent_args
        }.merge(local_owner)
      )
    )
    edge = Legion::Data::Model::Relationship.create(
      chain_id: chain.id, trigger_id: child_function.id, action_id: grandchild_function.id, name: 'second-local-child'
    )
    args = { value: 'grandchild' }
    child = Legion::Data::Model::Task.create(
      status:          'task.queued',
      function_id:     grandchild_function.id,
      tenant_id:       'tenant-a',
      parent_id:       parent.id,
      master_id:       root.id,
      relationship_id: edge.id,
      function_args:   Legion::JSON.dump(args),
      payload:         Legion::JSON.dump(
        message_type:          'local',
        entry_binding:         binding,
        relationship_snapshot: edge.values.slice(
          :id, :chain_id, :trigger_id, :action_id, :name, :conditions, :transformation, :engine, :delay,
          :allow_new_chains, :active, :status, :relationship_type, :options, :debug
        ),
        target_revision:       'd' * 64,
        child_index:           0,
        options:               {
          local_operation: true,
          function_id:     grandchild_function.id,
          function:        'finalize',
          runner_class:    'LocalBoundGrandchildRunner',
          tenant_id:       'tenant-a',
          chain_id:        chain.id,
          parent_id:       parent.id,
          master_id:       root.id,
          relationship_id: edge.id,
          args:            args
        }.merge(local_owner)
      )
    )

    expect(described_class.local_bound_child_context(task_id: child.id, args: args)).to include(
      task_id: child.id, function_id: grandchild_function.id, function: 'finalize', runner_class: 'LocalBoundGrandchildRunner',
      parent_id: parent.id, master_id: root.id, relationship_id: edge.id, local_operation: true, entry_binding: binding
    )
    expect(described_class.local_bound_child_context(task_id: child.id, args: args)).to include(local_owner)
  end
end
