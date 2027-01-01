# frozen_string_literal: true

require 'spec_helper'
require 'legion/workflow/manifest'
require 'legion/workflow/loader'
require_relative '../../support/native_workflow_fixture'

RSpec.describe Legion::Workflow::Loader do
  include NativeWorkflowFixture

  subject(:loader) { described_class.new }
  let(:definition) { native_workflow_definition }
  let(:manifest) { Legion::Workflow::Manifest.new(definition: definition) }

  before do
    build_native_workflow_database
    allow(Gem::Specification).to receive(:find_all_by_name).and_call_original
  end
  after { close_native_workflow_database }

  def adoption_manifest(row:, chain:, conversion:, tenant_id: nil)
    relationship = native_workflow_definition[:relationships].first
    relationship.merge!(relationship_id: row.id, conditions: row[:conditions], transformation: row[:transformation], engine: row[:engine],
                        delay: row[:delay], debug: row[:debug], **conversion)
    Legion::Workflow::Manifest.new(definition: native_workflow_definition(name: chain[:name], chain_id: chain.id, tenant_id: tenant_id,
                                                                          active: conversion.fetch(:active), relationships: [relationship]))
  end

  it 'reports invalid definitions and missing requirements before mutation' do
    invalid = Legion::Workflow::Manifest.new(definition: { relationships: [] })
    expect(loader.install(invalid)).to include(success: false, errors: include('name is required'))
    needed = Legion::Workflow::Manifest.new(definition: definition.merge(requires: ['missing-gem']))
    allow(Gem::Specification).to receive(:find_all_by_name).with('missing-gem').and_return([])
    expect(loader.install(needed)).to include(success: false, error: :missing_gems, gems: ['missing-gem'])
    expect(Legion::Data::Model::Chain.count).to eq(0)
  end

  it 'previews without mutation and replays the exact definition under the same identities' do
    preview = loader.preview(manifest: manifest)
    expect(preview).to include(success: true, chain_id: nil, prior_revision: nil, errors: [])
    expect(preview[:definition_digest]).to match(/\A[0-9a-f]{64}\z/)
    expect(Legion::Data::Model::Chain.count).to eq(0)
    first = loader.install(manifest)
    second = loader.install(manifest, expected_revision: first[:revision])
    expect(second).to include(success: true, chain_id: first[:chain_id], relationship_ids: first[:relationship_ids],
                              revision: first[:revision], definition_digest: first[:definition_digest])
    expect(Legion::Data::Model::Relationship.count).to eq(1)
  end

  it 'stores literal JSONPath once and preserves explicit first-edge false' do
    definition[:relationships].first.merge!(transformation: '$.answer', delay: 3, options: { units: 'bytes' })
    result = loader.install(manifest)
    row = Legion::Data::Model::Relationship.where(id: result[:relationship_ids].first).first
    expect(result[:success]).to be(true)
    expect(row[:transformation]).to eq('$.answer')
    expect(row[:allow_new_chains]).to be(false)
    expect(row[:delay]).to eq(3)
    expect(Legion::JSON.load(row[:options])).to eq(units: 'bytes')
  end

  it 'preserves an omitted engine and applies explicit nil instead of retaining an old policy' do
    original = loader.install(manifest)
    id = original[:relationship_ids].first
    Legion::Data::Model::Relationship.where(id: id).update(engine: 'jsonpath')
    previous = loader.status('native-workflow')[:revision]
    unchanged = loader.install(manifest, expected_revision: previous)
    expect(unchanged[:success]).to be(true)
    expect(Legion::Data::Model::Relationship.where(id: id).first[:engine]).to eq('jsonpath')

    definition = native_workflow_definition
    definition[:relationships].first.merge!(engine: nil, transformation: { answer: 'static-value' })
    replacement = Legion::Workflow::Manifest.new(definition: definition)
    preview = loader.preview(manifest: replacement, expected_revision: unchanged[:revision])
    expect(preview[:success]).to be(true)
    expect(preview[:relationships].first).to include(engine: nil)
    installed = loader.install(replacement, expected_revision: unchanged[:revision])
    expect(installed).to include(success: true, relationship_ids: [id])
    stored = Legion::Data::Model::Relationship.where(id: id).first
    expect(stored[:engine]).to be_nil
    expect(Legion::JSON.load(stored[:transformation])).to eq(answer: 'static-value')
  end

  it 'rejects false relationship engines through either key spelling before opening a write transaction' do
    installed = loader.install(manifest)
    row = Legion::Data::Model::Relationship.where(id: installed[:relationship_ids].first).first
    before = Legion::Data::Model::Relationship.all.map { |relationship| relationship.values.dup }
    expect(@workflow_db).not_to receive(:transaction)

    [{ engine: false }, { 'engine' => false }].each do |attributes|
      updated = loader.update_relationship(relationship_id: row.id, attributes: attributes)
      expect(updated).to include(success: false, error: :unsupported_engine)
      created = loader.create_relationship(attributes: row.values.except(:id, :engine).merge(attributes))
      expect(created).to include(success: false, error: :unsupported_engine)
    end
    ambiguous = loader.update_relationship(relationship_id: row.id, attributes: { engine: false, 'engine' => 'jsonpath' })
    expect(ambiguous).to include(success: false, error: :invalid_definition, reason: :ambiguous_field)

    expect(Legion::Data::Model::Relationship.all.map(&:values)).to eq(before)
    expect(Legion::Data::Model::Chain.count).to eq(1)
  end

  it 'preserves missing engines, clears nil and accepts legacy symbolic or string engine names in generic writes' do
    installed = loader.install(manifest)
    id = installed[:relationship_ids].first
    model = Legion::Data::Model::Relationship
    model.where(id: id).update(engine: 'jsonpath')

    unchanged = loader.update_relationship(relationship_id: id, attributes: {})
    expect(unchanged).to include(success: true, record: include(engine: 'jsonpath'))
    [{ engine: nil }, { 'engine' => nil }].each do |attributes|
      cleared = loader.update_relationship(relationship_id: id, attributes: attributes)
      expect(cleared).to include(success: true, record: include(engine: nil))
    end
    [{ engine: :jsonpath }, { 'engine' => 'jsonpath' }].each do |attributes|
      accepted = loader.update_relationship(relationship_id: id, attributes: attributes)
      expect(accepted).to include(success: true, record: include(engine: 'jsonpath'))
    end
    expect(model.where(id: id).first[:engine]).to eq('jsonpath')
  end

  it 'does not mutate an existing graph when its final endpoint is unresolved' do
    original = loader.install(manifest)
    before = Legion::Data::Model::Relationship.all.map(&:values)
    altered = native_workflow_definition
    altered[:relationships].first[:transformation] = '$.changed'
    altered[:relationships] << altered[:relationships].first.merge(name: 'bad-final', action: { extension: 'target', runner: 'jobs', function: 'missing' })
    result = loader.install(Legion::Workflow::Manifest.new(definition: altered), expected_revision: original[:revision])
    expect(result).to include(success: false, error: :action_not_found)
    expect(Legion::Data::Model::Relationship.all.map(&:values)).to eq(before)
    expect(Legion::Data::Model::Chain.count).to eq(1)
  end

  it 'rolls back earlier writes after a real final SQL constraint failure' do
    original = loader.install(manifest)
    before = Legion::Data::Model::Relationship.all.map(&:values)
    altered = native_workflow_definition
    altered[:relationships].first[:transformation] = '$.changed'
    altered[:relationships] << altered[:relationships].first.merge(name: 'storage-failure')
    result = loader.install(Legion::Workflow::Manifest.new(definition: altered), expected_revision: original[:revision])
    expect(result).to include(success: false, error: :storage_failure)
    expect(Legion::Data::Model::Relationship.all.map(&:values)).to eq(before)
    expect(loader.status('native-workflow')[:revision]).to eq(original[:revision])
  end

  it 'includes inactive membership and controls in stored configuration CAS' do
    original = loader.install(manifest)
    row = Legion::Data::Model::Relationship.first
    archived = Legion::Data::Model::Relationship.create(chain_id: original[:chain_id], name: 'archived', trigger_id: row[:trigger_id],
                                                        action_id: row[:action_id], active: false, status: 'held',
                                                        options: Legion::JSON.dump({ correlation_id: 'retain-me' }))
    expect(loader.install(manifest, expected_revision: original[:revision])).to include(success: false, error: :revision_conflict)
    current = loader.status('native-workflow')[:revision]
    updated = loader.install(manifest, expected_revision: current)
    expect(updated[:success]).to be(true)
    saved = Legion::Data::Model::Relationship.where(id: archived.id).first
    expect(saved).not_to be_nil
    expect(saved[:active]).to be(false)
    expect(saved[:status]).to eq('held')
    expect(Legion::JSON.load(saved[:options])).to eq(correlation_id: 'retain-me')
    Legion::Data::Model::Relationship.where(id: archived.id).update(debug: true)
    expect(loader.status('native-workflow')[:revision]).not_to eq(updated[:revision])
  end

  it 'rejects retargeting an adopted named edge without an explicit relationship ID' do
    original = loader.install(manifest)
    runner = Legion::Data::Model::Runner.where(name: 'jobs').order(:id).last
    Legion::Data::Model::Function.create(runner_id: runner.id, name: 'other')
    altered = native_workflow_definition
    altered[:relationships].first[:action][:function] = 'other'
    expect(loader.install(Legion::Workflow::Manifest.new(definition: altered), expected_revision: original[:revision]))
      .to include(success: false, error: :endpoint_identity_conflict)
    expect(loader.status('native-workflow')[:revision]).to eq(original[:revision])
  end

  it 'preserves unknown options and refuses adoption under another scope' do
    definition[:relationships].first[:options] = { tenant_id: 'one', enrollment: { cutoff: 17, correlation: 'original' } }
    original = loader.install(manifest)
    altered = native_workflow_definition
    altered[:relationships].first[:options] = { enrollment: { another: 'value' } }
    updated = loader.install(Legion::Workflow::Manifest.new(definition: altered), expected_revision: original[:revision])
    expect(updated[:success]).to be(true)
    options = Legion::JSON.load(Legion::Data::Model::Relationship.first[:options])
    expect(options).to eq(tenant_id: 'one', enrollment: { cutoff: 17, correlation: 'original', another: 'value' })
    altered[:relationships].first[:options][:tenant_id] = 'two'
    expect(loader.install(Legion::Workflow::Manifest.new(definition: altered), expected_revision: updated[:revision]))
      .to include(success: false, error: :scope_identity_conflict)
  end

  it 'adopts an explicit legacy review ID without moving its task history and restores an inactive preimage' do
    chain = Legion::Data::Model::Chain.create(name: 'native-workflow', active: false)
    source = Legion::Data::Model::Function.where(name: 'start').first.id
    target = Legion::Data::Model::Function.where(name: 'finish').first.id
    original_options = Legion::JSON.dump({ after_task_id: 0 })
    edge = Legion::Data::Model::Relationship.create(name: 'handoff', trigger_id: source, action_id: target,
                                                    conditions: '$.ready', transformation: '$.result', engine: nil, delay: 3,
                                                    relationship_type: 'synapse_review', allow_new_chains: true,
                                                    active: false, status: 'inactive', options: original_options, debug: true)
    task = Legion::Data::Model::Task.create(function_id: target, relationship_id: edge.id, tenant_id: 'one',
                                            status: 'task.completed', payload: 'retained input')
    task_before = task.values.dup
    edge_before = edge.values.dup
    proposed = adoption_manifest(row: edge, chain: chain, tenant_id: 'one',
                                 conversion: { active: true, relationship_type: 'chain', allow_new_chains: false,
                                               status: 'active', options: { after_task_id: task.id, tenant_id: 'one' } })
    revision = loader.status('native-workflow', chain_id: chain.id)[:revision]
    expect(Legion::Runner).not_to receive(:run)
    preview = loader.preview(manifest: proposed, expected_revision: revision, activate: true)
    expect(preview).to include(success: true, chain_id: chain.id, prior_revision: revision)
    expect(preview[:adopted_before].first[:before]).to include(id: edge.id, chain_id: nil, options: original_options)
    expect(edge.refresh[:chain_id]).to be_nil

    installed = loader.install(proposed, expected_revision: revision, activate: true)
    expect(installed).to include(success: true, chain_id: chain.id, relationship_ids: [edge.id])
    expect(installed[:adopted_before]).to eq(preview[:adopted_before])
    expect(Legion::Data::Model::Relationship.count).to eq(1)
    expect(edge.refresh.values).to include(chain_id: chain.id, relationship_type: 'chain', allow_new_chains: false,
                                           conditions: edge_before[:conditions], transformation: edge_before[:transformation], debug: true)
    expect(Legion::JSON.load(edge[:options])).to eq(after_task_id: task.id, tenant_id: 'one')
    expect(task.refresh.values).to eq(task_before)
    expect(loader.install(proposed, expected_revision: installed[:revision])).to include(success: true, relationship_ids: [edge.id])

    withdrawn = loader.withdraw(name: 'native-workflow', expected_revision: installed[:revision])
    expect(withdrawn).to include(success: true, active: false)
    expect(loader.withdraw(name: 'native-workflow', expected_revision: installed[:revision],
                           adopted_before: installed[:adopted_before])).to include(success: false, error: :revision_conflict)
    foreign = Legion::JSON.load(Legion::JSON.dump(installed[:adopted_before]))
    foreign.first[:after][:chain_id] = chain.id + 1
    expect(loader.withdraw(name: 'native-workflow', expected_revision: withdrawn[:revision],
                           adopted_before: foreign)).to include(success: false, error: :relationship_identity_conflict)
    expect(edge.refresh[:chain_id]).to eq(chain.id)
    restored = loader.withdraw(name: 'native-workflow', expected_revision: withdrawn[:revision],
                               adopted_before: installed[:adopted_before])
    expect(restored).to include(success: true, restored_relationship_ids: [edge.id], active: false)
    expect(edge.refresh.values.except(:updated)).to eq(edge_before.except(:updated))
    expect(task.refresh.values).to eq(task_before)
    expect(Legion::Data::Model::Relationship.count).to eq(1)
  end

  it 'validates a current adopted install receipt read-only before a later withdrawal' do
    chain = Legion::Data::Model::Chain.create(name: 'native-workflow', active: false)
    source = Legion::Data::Model::Function.where(name: 'start').first.id
    target = Legion::Data::Model::Function.where(name: 'finish').first.id
    edge = Legion::Data::Model::Relationship.create(name: 'handoff', trigger_id: source, action_id: target,
                                                    conditions: '$.ready', relationship_type: 'synapse_review',
                                                    allow_new_chains: true, active: false, status: 'inactive', delay: 0,
                                                    options: Legion::JSON.dump({ after_task_id: 0 }))
    proposed = adoption_manifest(row: edge, chain: chain,
                                 conversion: { active: true, relationship_type: 'chain', allow_new_chains: false,
                                               status: 'active', options: { after_task_id: 7 } })
    revision = loader.status('native-workflow', chain_id: chain.id)[:revision]
    installed = loader.install(proposed, expected_revision: revision, activate: true)
    before = [chain.refresh.values.dup, edge.refresh.values.dup]

    validated = loader.validate_adopted_receipt(name: 'native-workflow', expected_revision: installed[:revision], receipt: installed)
    expect(validated).to include(success: true, chain_id: chain.id, relationship_ids: [edge.id], revision: installed[:revision], receipt: installed)
    expect([chain.refresh.values, edge.refresh.values]).to eq(before)
    expect(loader.validate_adopted_receipt(name: 'native-workflow', expected_revision: 'stale', receipt: installed))
      .to include(success: false, error: :revision_conflict)

    malformed = Legion::JSON.load(Legion::JSON.dump(installed))
    malformed[:adopted_before].first[:after].delete(:debug)
    expect(loader.validate_adopted_receipt(name: 'native-workflow', expected_revision: installed[:revision], receipt: malformed))
      .to include(success: false, error: :relationship_identity_conflict)
    malformed[:adopted_before] = [nil]
    expect(loader.validate_adopted_receipt(name: 'native-workflow', expected_revision: installed[:revision], receipt: malformed))
      .to include(success: false, error: :relationship_identity_conflict)
    expect([chain.refresh.values, edge.refresh.values]).to eq(before)
  end

  it 'uses the public cache deletion path after both committed withdrawal stages' do
    chain = Legion::Data::Model::Chain.create(name: 'native-workflow', active: false)
    source = Legion::Data::Model::Function.where(name: 'start').first.id
    target = Legion::Data::Model::Function.where(name: 'finish').first.id
    edge = Legion::Data::Model::Relationship.create(name: 'handoff', trigger_id: source, action_id: target,
                                                    conditions: '$.ready', relationship_type: 'synapse_review',
                                                    allow_new_chains: true, active: false, status: 'inactive', delay: 0,
                                                    options: Legion::JSON.dump({ after_task_id: 0 }))
    proposed = adoption_manifest(row: edge, chain: chain,
                                 conversion: { active: true, relationship_type: 'chain', allow_new_chains: false,
                                               status: 'active', options: { after_task_id: 7 } })
    initial = loader.status('native-workflow', chain_id: chain.id)[:revision]
    installed = loader.install(proposed, expected_revision: initial, activate: true)
    cache = Module.new
    stub_const('Legion::Cache', cache)
    allow(cache).to receive(:delete).and_return(true)
    [Legion::Data::Model::Relationship, Legion::Data::Model::Chain].each do |model|
      allow(model).to receive(:cache_delete_pk) { |id| Legion::Cache.delete("#{model.name}:#{id}", async: false) }
    end

    paused = loader.withdraw(name: 'native-workflow', expected_revision: installed[:revision])
    restored = loader.withdraw(name: 'native-workflow', expected_revision: paused[:revision], adopted_before: installed[:adopted_before])

    expect(paused).to include(success: true, active: false)
    expect(restored).to include(success: true, active: false, restored_relationship_ids: [edge.id])
    expect(edge.refresh.values).to include(chain_id: nil, relationship_type: 'synapse_review', active: false, options: Legion::JSON.dump({ after_task_id: 0 }))
    expect(chain.refresh[:active]).to be(false)
    expect(cache).to have_received(:delete).with("Legion::Data::Model::Relationship:#{edge.id}", async: false).twice
    expect(cache).to have_received(:delete).with("Legion::Data::Model::Chain:#{chain.id}", async: false).twice
  end

  it 'previews a GitHub technical canary conversion but refuses to reactivate an active legacy preimage' do
    chain = Legion::Data::Model::Chain.create(name: 'native-workflow', active: false)
    source = Legion::Data::Model::Function.where(name: 'start').first.id
    target = Legion::Data::Model::Function.where(name: 'finish').first.id
    edge = Legion::Data::Model::Relationship.create(name: 'handoff', trigger_id: source, action_id: target,
                                                    relationship_type: 'technical_canary', allow_new_chains: true,
                                                    active: true, status: 'active', delay: 0)
    before = edge.values.dup
    proposed = adoption_manifest(row: edge, chain: chain,
                                 conversion: { active: false, relationship_type: 'chain', allow_new_chains: false,
                                               status: 'inactive', options: nil })
    revision = loader.status('native-workflow', chain_id: chain.id)[:revision]
    expect(loader.preview(manifest: proposed, expected_revision: revision, activate: false)).to include(success: true)
    installed = loader.install(proposed, expected_revision: revision, activate: false)
    expect(installed).to include(success: true, relationship_ids: [edge.id])
    expect(edge.refresh.values).to include(chain_id: chain.id, relationship_type: 'chain', active: false)
    expect(loader.withdraw(name: 'native-workflow', expected_revision: installed[:revision],
                           adopted_before: installed[:adopted_before])).to include(success: false, error: :relationship_identity_conflict)
    expect(edge.refresh[:chain_id]).to eq(chain.id)
    expect(installed[:adopted_before].first[:before]).to include(before.slice(:id, :chain_id, :relationship_type, :allow_new_chains, :active))
  end

  it 'refuses stale, foreign, incomplete and changed legacy relationship adoption before mutation' do
    chain = Legion::Data::Model::Chain.create(name: 'native-workflow', active: false)
    other = Legion::Data::Model::Chain.create(name: 'other-workflow', active: false)
    source = Legion::Data::Model::Function.where(name: 'start').first.id
    target = Legion::Data::Model::Function.where(name: 'finish').first.id
    edge = Legion::Data::Model::Relationship.create(name: 'handoff', trigger_id: source, action_id: target,
                                                    conditions: '$.ready', relationship_type: 'synapse_review',
                                                    allow_new_chains: true, active: false, status: 'inactive', delay: 0,
                                                    options: Legion::JSON.dump({ after_task_id: 7 }))
    proposed = adoption_manifest(row: edge, chain: chain,
                                 conversion: { active: true, relationship_type: 'chain', allow_new_chains: false,
                                               status: 'active', options: { after_task_id: 8 } })
    before = edge.values.dup
    revision = loader.status('native-workflow', chain_id: chain.id)[:revision]
    expect(loader.preview(manifest: proposed, expected_revision: 'stale')).to include(success: false, error: :revision_conflict)
    incomplete = proposed.definition
    incomplete[:relationships].first.delete(:conditions)
    expect(loader.preview(manifest: Legion::Workflow::Manifest.new(definition: incomplete), expected_revision: revision))
      .to include(success: false, error: :relationship_identity_conflict)
    altered = proposed.definition
    altered[:relationships].first[:conditions] = '$.different'
    expect(loader.install(Legion::Workflow::Manifest.new(definition: altered), expected_revision: revision))
      .to include(success: false, error: :relationship_identity_conflict)
    decreased = proposed.definition
    decreased[:relationships].first[:options][:after_task_id] = 6
    expect(loader.preview(manifest: Legion::Workflow::Manifest.new(definition: decreased), expected_revision: revision))
      .to include(success: false, error: :relationship_identity_conflict)
    missing_chain = proposed.definition.merge(chain_id: nil)
    expect(loader.preview(manifest: Legion::Workflow::Manifest.new(definition: missing_chain), expected_revision: revision))
      .to include(success: false, error: :relationship_identity_conflict)
    edge.update(chain_id: other.id)
    expect(loader.preview(manifest: proposed, expected_revision: revision)).to include(success: false, error: :relationship_identity_conflict)
    edge.update(chain_id: nil)
    expect(edge.refresh.values).to eq(before)
  end

  it 'preserves disabled state unless activation is explicitly requested' do
    original = loader.install(manifest, activate: false)
    expect(original).to include(success: true, active: false)
    expect(loader.install(manifest)[:active]).to be(false)
    expect(Legion::Data::Model::Relationship.first[:active]).to be(false)
    enabled = loader.install(manifest, activate: true)
    expect(enabled).to include(success: true, active: true, relationship_ids: original[:relationship_ids])
    expect(Legion::Data::Model::Relationship.first[:active]).to be(true)
  end

  it 'withdraws original identities and retains task history without sending work' do
    original = loader.install(manifest)
    id = original[:relationship_ids].first
    task = Legion::Data::Model::Task.create(function_id: Legion::Data::Model::Function.first.id, relationship_id: id)
    expect(Legion::Runner).not_to receive(:run)
    expect(loader.withdraw(name: 'native-workflow', expected_revision: 'stale')).to include(success: false, error: :revision_conflict)
    result = loader.withdraw(name: 'native-workflow', expected_revision: original[:revision])
    expect(result).to include(success: true, active: false, relationship_ids: [id])
    expect(Legion::Data::Model::Relationship.where(id: id).first[:active]).to be(false)
    expect(Legion::Data::Model::Task.where(id: task.id).first[:relationship_id]).to eq(id)
    expect(Legion::Data::Model::Chain.where(id: original[:chain_id]).first[:active]).to be(false)
  end

  it 'refuses ambiguous global names and unsupported engines before mutation' do
    2.times { Legion::Data::Model::Chain.create(name: 'native-workflow') }
    expect(loader.install(manifest)).to include(success: false, error: :chain_ambiguous)
    definition[:relationships].first[:engine] = 'unknown-engine'
    unsupported = Legion::Workflow::Manifest.new(definition: definition)
    expect(loader.install(unsupported)).to include(success: false, error: :unsupported_engine)
    expect(Legion::Data::Model::Relationship.count).to eq(0)
  end

  it 'declines unsupported delay precision instead of silently truncating it' do
    definition[:relationships].first[:delay] = 0.5
    expect(loader.install(manifest)).to include(success: false, error: :storage_limitation, reason: :delay_precision_unsupported)
    expect(Legion::Data::Model::Chain.count).to eq(0)
  end

  it 'serializes concurrent absent-name installs on real separate SQLite connections' do
    prepared = manifest
    ready = Queue.new
    start = Queue.new
    workers = 2.times.map do
      Thread.new do
        ready << true
        start.pop
        described_class.new.install(prepared)
      end
    end
    2.times { ready.pop }
    2.times { start << true }
    results = workers.map(&:value)
    expect(results).to all(include(success: true))
    expect(results.map { |result| result[:chain_id] }.uniq.size).to eq(1)
    expect(results.map { |result| result[:relationship_ids] }.uniq.size).to eq(1)
    expect(Legion::Data::Model::Chain.count).to eq(1)
  end

  it 'retains legacy status, list and explicit uninstall return contracts' do
    installed = loader.install(manifest)
    expect(loader.list).to include(include(name: 'native-workflow', relationships: 1))
    expect(loader.status('native-workflow')).to include(success: true, chain_id: installed[:chain_id])
    expect(loader.status('missing')).to include(success: false, error: :not_found)
    expect(loader.uninstall('native-workflow')).to include(success: true, deleted_relationships: 1)
    expect(Legion::Data::Model::Chain.count).to eq(0)
    expect(Legion::Data::Model::Relationship.count).to eq(0)
  end

  it 'refuses an outer transaction whose required isolation it cannot establish' do
    result = @workflow_db.transaction { loader.install(manifest) }
    expect(result).to include(success: false, error: :storage_limitation)
    expect(Legion::Data::Model::Chain.count).to eq(0)
  end

  it 'invalidates the actual optional PK cache only after commit and never on rollback' do
    entries = {}
    deletions = []
    store = double('native cache store')
    allow(store).to receive(:get) { |key| entries[key] }
    allow(store).to receive(:set) { |key, value, _ttl| entries[key] = value }
    allow(store).to receive(:delete) { |key|
      deletions << [key, @workflow_db.in_transaction?]
      entries.delete(key)
    }
    model = Legion::Data::Model::Relationship
    model.plugin :caching, store
    first = loader.install(manifest)
    id = first[:relationship_ids].first
    expect(model[id][:transformation]).to be_nil
    deletions.clear
    changed = native_workflow_definition
    changed[:relationships].first[:transformation] = '$.new'
    updated = loader.install(Legion::Workflow::Manifest.new(definition: changed), expected_revision: first[:revision])
    expect(updated[:success]).to be(true)
    expect(deletions).not_to be_empty
    expect(deletions.map(&:last)).to all(be(false))
    expect(model[id][:transformation]).to eq('$.new')
    deletions.clear
    changed[:relationships].first[:transformation] = '$.rollback'
    changed[:relationships] << changed[:relationships].first.merge(name: 'storage-failure')
    failed = loader.install(Legion::Workflow::Manifest.new(definition: changed), expected_revision: updated[:revision])
    expect(failed).to include(success: false, error: :storage_failure)
    expect(deletions).to be_empty
    expect(model[id][:transformation]).to eq('$.new')
  end

  it 'routes generic writes through the same identity, scope and inactive-chain controls' do
    definition[:relationships].first[:options] = { tenant_id: 'new-scope' }
    installed = loader.install(manifest)
    row = Legion::Data::Model::Relationship.first
    current = loader.update_relationship(relationship_id: row.id, attributes: { options: { tenant_id: 'new-scope' } },
                                         expected_revision: installed[:revision])
    expect(current[:success]).to be(true)
    conflict = loader.update_relationship(relationship_id: row.id, attributes: { options: { tenant_id: 'replacement' } })
    expect(conflict).to include(success: false, error: :scope_identity_conflict)
    disabled = loader.update_chain(chain_id: installed[:chain_id], attributes: { active: false })
    expect(disabled[:success]).to be(true)
    extra = loader.create_relationship(attributes: row.values.except(:id).merge(name: 'new-edge', active: true))
    expect(extra[:success]).to be(true)
    expect(extra[:record][:active]).to be(false)
    expect(loader.delete_relationship(relationship_id: extra[:record][:id])).to include(success: true, deleted: true)
  end
end
