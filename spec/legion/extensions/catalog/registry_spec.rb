# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../support/native_workflow_fixture'

RSpec.describe Legion::Extensions::Catalog::Registry do
  include NativeWorkflowFixture

  before { described_class.reset! }

  describe '.register' do
    it 'registers a capability' do
      cap = Legion::Extensions::Capability.from_runner(
        extension: 'lex-github', runner: 'PullRequest', function: 'close',
        description: 'Close a PR', tags: %w[github pr]
      )
      described_class.register(cap)
      expect(described_class.capabilities).to include(cap)
    end

    it 'prevents duplicates by name' do
      cap = Legion::Extensions::Capability.from_runner(
        extension: 'lex-github', runner: 'PullRequest', function: 'close'
      )
      described_class.register(cap)
      described_class.register(cap)
      expect(described_class.capabilities.count { |c| c.name == cap.name }).to eq(1)
    end
  end

  describe '.find' do
    it 'finds by canonical name' do
      cap = Legion::Extensions::Capability.from_runner(
        extension: 'lex-github', runner: 'PullRequest', function: 'close'
      )
      described_class.register(cap)
      found = described_class.find(name: cap.name)
      expect(found).to eq(cap)
    end

    it 'returns nil for unknown' do
      expect(described_class.find(name: 'nonexistent')).to be_nil
    end
  end

  describe '.find_by_intent' do
    it 'returns capabilities matching intent text' do
      cap1 = Legion::Extensions::Capability.from_runner(
        extension: 'lex-github', runner: 'PullRequest', function: 'close',
        description: 'Close a pull request', tags: %w[github pr close]
      )
      cap2 = Legion::Extensions::Capability.from_runner(
        extension: 'lex-jira', runner: 'Issue', function: 'create',
        description: 'Create a Jira issue', tags: %w[jira issue create]
      )
      described_class.register(cap1)
      described_class.register(cap2)

      results = described_class.find_by_intent('close pull request')
      expect(results.map(&:name)).to include(cap1.name)
      expect(results.map(&:name)).not_to include(cap2.name)
    end
  end

  describe '.for_mcp' do
    it 'returns all capabilities as MCP-exposable tools' do
      cap = Legion::Extensions::Capability.from_runner(
        extension: 'lex-github', runner: 'PullRequest', function: 'close',
        description: 'Close a PR'
      )
      described_class.register(cap)
      mcp_tools = described_class.for_mcp
      expect(mcp_tools.length).to eq(1)
      expect(mcp_tools.first).to eq(cap)
    end
  end

  describe '.for_override' do
    it 'finds capability that can override an MCP tool' do
      cap = Legion::Extensions::Capability.from_runner(
        extension: 'lex-github', runner: 'PullRequest', function: 'close',
        tags: %w[github pr close]
      )
      described_class.register(cap)

      override = described_class.for_override('close')
      expect(override).to eq(cap)
    end

    it 'returns nil when no match' do
      expect(described_class.for_override('nonexistent')).to be_nil
    end
  end

  describe '.count' do
    it 'returns the number of registered capabilities' do
      expect(described_class.count).to eq(0)
      cap = Legion::Extensions::Capability.from_runner(
        extension: 'lex-http', runner: 'Request', function: 'get'
      )
      described_class.register(cap)
      expect(described_class.count).to eq(1)
    end
  end

  describe '.operation_snapshot' do
    let(:handles) { Legion::Extensions::HandleRegistry.new }
    let(:runner) do
      owner = stub_const('Legion::Extensions::InventoryExample', Module.new)
      stub_const("#{owner.name}::Runners", Module.new)
      stub_const("#{owner.name}::Runners::Checks", Module.new do
        extend Legion::Extensions::Definitions
        include Legion::Extensions::Helpers::Lex

        def plain(**) = { success: true }
      end)
    end

    around do |example|
      Legion::Settings.with_overlay(data: { connected: false }) { example.run }
    end

    before do
      allow(Legion::Extensions).to receive(:extension_handle_registry).and_return(handles)
      allow(Legion::Readiness).to receive(:ready?).with(:extensions).and_return(true)
      metadata = { extension_name: 'inventory_example', runner_name: 'checks', runner_class: runner.name,
                   extension_class: Legion::Extensions::InventoryExample,
                   runner_module: runner, runner_path: File.expand_path(__FILE__), class_methods: {} }
      builder = Object.new.extend(Legion::Extensions::Builder::Runners)
      builder.instance_variable_set(:@runners, { checks: metadata })
      builder.populate_runner_methods(:checks, runner)
      handles.register('lex-inventory-example', gem_name: 'legionio', spec: Gem.loaded_specs.fetch('legionio'),
                                               state: :loaded, runners: [runner.name], runner_entries: [metadata])
    end

    it 'includes unannotated built operations without invoking or serializing runtime objects' do
      expect(Legion::Runner).not_to receive(:run)
      snapshot = described_class.operation_snapshot(scope: { kind: :local })
      operation = snapshot[:operations].find { |item| item[:function] == 'plain' }
      expect(operation).to include(runner_class: runner.name, behavior: nil, inputs: nil, outputs: nil)
      expect(snapshot).to be_frozen
      expect(snapshot[:operations]).to be_frozen
      expect(operation).to be_frozen
      expect(Legion::JSON.dump(snapshot)).not_to include('#<Module', '#<Class')
    end

    def publish_inventory_definition(**definition)
      runner.definition(:plain, **definition)
      handle = handles.fetch('lex-inventory-example')
      metadata = handle.runner_entries.first.merge(class_methods: {})
      builder = Object.new.extend(Legion::Extensions::Builder::Runners)
      builder.instance_variable_set(:@runners, { checks: metadata })
      builder.populate_runner_methods(:checks, runner)
      handles.register(handle.lex_name, **handle.to_h.except(:lex_name), runner_entries: [metadata])
    end

    it 'retains distinct units and binds helper offers to the real parent operation' do
      supplier = stub_const('InventoryDescriptions', Module.new do
        def self.operation_descriptors(scope:, **)
          %w[seconds bytes].map do |unit|
            { provider_key: unit, behavior: 'measurement', inputs: { value: { unit: unit } }, scope: scope,
              source: { gem: 'legionio', version: '1', revision: nil, digest: 'declared-source' } }
          end
        end
      end)
      publish_inventory_definition(descriptor_source: supplier)

      snapshot = described_class.operation_snapshot(scope: { kind: :local })
      offers = snapshot[:offers].select { |item| item[:kind] == :local_calculation }
      expect(offers.map { |item| item.dig(:inputs, :value, :unit) }).to eq(%w[seconds bytes])
      expect(offers).to all(include(parent_operation: include(runner_class: runner.name, function: 'plain', function_id: nil)))
      expect(offers.first[:inputs][:value]).to be_frozen
      expect(snapshot[:reasons]).to include(:workflow_inventory_unavailable)
      expect(snapshot[:complete]).to be(false)
    end

    it 'reports supplier failure without invoking the operation or publishing an effect' do
      supplier = stub_const('UnavailableInventoryDescriptions', Module.new do
        def self.operation_descriptors(**) = raise(IOError, 'supplier unavailable')
      end)
      publish_inventory_definition(descriptor_source: supplier)
      expect(Legion::Runner).not_to receive(:run)

      snapshot = described_class.operation_snapshot(scope: { kind: :local })
      expect(snapshot[:reasons]).to include(:descriptor_source_failed)
      expect(snapshot[:complete]).to be(false)
      expect(snapshot[:offers]).to be_empty
    end

    it 'rejects a generation changed by the descriptor recheck' do
      supplier = stub_const('ChangingInventoryDescriptions', Module.new)
      calls = 0
      registry = handles
      supplier.define_singleton_method(:operation_descriptors) do |**|
        calls += 1
        registry.update('lex-inventory-example', reload_state: :updating) if calls == 2
        []
      end
      publish_inventory_definition(descriptor_source: supplier)

      snapshot = described_class.operation_snapshot(scope: { kind: :local })
      expect(snapshot[:reasons]).to include(:lifecycle_changed)
      expect(snapshot[:complete]).to be(false)
    end

    it 'projects the fixed origin owner identity without invoking its resolver' do
      resolver = stub_const('InventoryOriginOwner', Module.new do
        def self.resolve_origin(**) = raise('must remain dormant')
      end)
      publish_inventory_definition(entry_binding: { required: true, origin_resolver: resolver })

      operation = described_class.operation_snapshot(scope: { kind: :local })[:operations].find { |item| item[:function] == 'plain' }
      expect(operation.dig(:entry_binding, :origin_resolver)).to include(owner: resolver.name, source: include(digest: a_kind_of(String)))
      expect(Legion::JSON.dump(operation)).not_to include('#<Module', 'object_id')
    end

    it 'keeps partial startup inventory incomplete under the existing native readiness' do
      allow(Legion::Readiness).to receive(:ready?).with(:extensions).and_return(false)

      snapshot = described_class.operation_snapshot(scope: { kind: :local })
      expect(snapshot[:complete]).to be(false)
      expect(snapshot[:reasons]).to include(:extensions_not_ready)
      expect(snapshot[:operations]).not_to be_empty
    end

    it 'does not relabel local operations as verified project inventory' do
      snapshot = described_class.operation_snapshot(scope: { kind: :project, scope_ref: 'project-example' })
      expect(snapshot[:complete]).to be(false)
      expect(snapshot[:reasons]).to include(:scope_selection_unavailable)
      expect(snapshot[:operations]).to all(include(scope: { kind: :local }))
    end

    it 'selects a real native owner without claiming unsupported workflow ownership' do
      snapshot = described_class.operation_snapshot(scope: { kind: :owner, owner: 'missing-owner' })
      expect(snapshot[:complete]).to be(false)
      expect(snapshot[:reasons]).to include(:owner_inventory_unavailable, :workflow_scope_unavailable)
      expect(snapshot[:operations]).to be_empty
      expect(snapshot[:workflows]).to be_empty
    end

    it 'retains native disagreement facts without adopting a same-name foreign Function' do
      build_native_workflow_database
      extension = { id: 81, name: 'inventory_example', namespace: 'ForeignOwner', active: true }
      registered_runner = { id: 82, name: 'checks', namespace: 'ForeignOwner::Runners::Checks', active: true }
      function = { id: 83, name: 'plain', active: true, remote_invocable: true }
      allow(Legion::Data::Model::Extension).to receive(:where).and_return(double(all: [double(values: extension)]))
      allow(Legion::Data::Model::Runner).to receive(:where).and_return(double(all: [double(values: registered_runner)]))
      allow(Legion::Data::Model::Function).to receive(:where).and_return(double(all: [double(values: function)]))
      allow(Legion::Data::Model::Chain).to receive(:order).with(:id).and_return(double(all: []))

      snapshot = Legion::Settings.with_overlay(data: { connected: true }) do
        described_class.operation_snapshot(scope: { kind: :local })
      end
      operation = snapshot[:operations].find { |item| item[:function] == 'plain' }
      expect(snapshot[:complete]).to be(false)
      expect(snapshot[:reasons]).to include(:destination_namespace_mismatch)
      expect(operation[:function_id]).to be_nil
      expect(operation.dig(:native_destination, :function, :id)).to eq(83)
      expect(operation[:availability]).to include(registered: false, dispatchable: false)
    ensure
      close_native_workflow_database
    end

    it 'commits the native mapping engine in workflow inventory and its revision' do
      build_native_workflow_database
      chain = Legion::Data::Model::Chain.create(name: 'engine-source')
      source, target = Legion::Data::Model::Function.order(:id).all
      relationship = Legion::Data::Model::Relationship.create(chain_id: chain.id, trigger_id: source.id, action_id: target.id, engine: 'static')
      first = Legion::Settings.with_overlay(data: { connected: true }) { described_class.operation_snapshot(scope: { kind: :local }) }
      Legion::Data::Model::Relationship.where(id: relationship.id).update(engine: 'jsonpath')
      second = Legion::Settings.with_overlay(data: { connected: true }) { described_class.operation_snapshot(scope: { kind: :local }) }
      expect(first[:workflows].first[:relationships].first[:engine]).to eq('static')
      expect(second[:workflows].first[:relationships].first[:engine]).to eq('jsonpath')
      expect(second[:catalog_revision]).not_to eq(first[:catalog_revision])
    ensure
      close_native_workflow_database
    end
  end
end
