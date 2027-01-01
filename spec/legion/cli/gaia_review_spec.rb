# frozen_string_literal: true

require 'spec_helper'
require 'concurrent'
require 'legion/cli/workflow_command'
require 'legion/json'
require 'legion/workflow/gaia_review'
require 'open3'
require 'rbconfig'
require 'sequel'
require 'sequel/extensions/migration'
require 'tmpdir'

RSpec.describe Legion::CLI::Workflow, 'gaia-review' do
  around do |example|
    Dir.mktmpdir('gaia-review-', File.expand_path('../../../tmp', __dir__)) do |directory|
      @directory = directory
      @database = File.join(directory, 'shared.sqlite3')
      @local = File.join(directory, 'unused.sqlite3')
      @config = File.join(directory, 'settings')
      Dir.mkdir(@config)
      File.write(File.join(directory, '.legionio.env'), '')
      data = { adapter: 'sqlite', creds: { database: @database }, local: { enabled: true, database: @local } }
      File.write(File.join(@config, 'data.json'), Legion::JSON.dump({ data: data }))
      Sequel.sqlite(@database, keep_reference: false) do |db|
        @db = db
        example.run
      end
    end
  end

  before do |example|
    data = File.join(Gem.loaded_specs.fetch('legion-data').full_gem_path, 'lib/legion/data/migrations')
    synapse = File.join(Gem.loaded_specs.fetch('lex-synapse').full_gem_path, 'lib/legion/extensions/synapse/data/migrations')
    if example.metadata[:review_history]
      Sequel::Migrator.run(@db, data)
      Sequel::Migrator.run(@db, synapse, table: :schema_synapse)
    else
      # The installer needs only the catalog. A host migration or seed pass
      # would change this fixture.
      schema = File.join(@directory, 'schema')
      Dir.mkdir(schema)
      files = Dir[File.join(data, '{004,005,006,008,013,014,042,049,057,071}_*.rb')]
      files << File.join(synapse, '001_create_synapses.rb')
      files.each { |file| File.symlink(file, File.join(schema, File.basename(file))) }
      Sequel::Migrator.run(@db, schema, allow_missing_migration_files: true)
    end

    # Other host specs declare placeholder constants before Data connects.
    # Scope the real model files to this example and restore the host's DB.
    stub_const('Legion::Data::Model', Module.new)
    stub_const('Legion::Extensions::Synapse::Data::Model', Module.new)
    previous = Sequel::Model.instance_variable_get(:@db)
    begin
      Sequel::Model.db = @db
      %w[extension function runner relationship task].each { |file| load "legion/data/models/#{file}.rb" }
      load 'legion/extensions/synapse/data/models/synapse.rb'
      load 'legion/extensions/synapse/data/models/synapse_signal.rb' if example.metadata[:review_history]
    ensure
      Sequel::Model.db = previous
    end

    @source = register(extension: 'agentic_executive', owner: 'Agentic::Executive', runner: 'Goals', function: 'advance', remote: false)
    @target = register(extension: 'synapse', owner: 'Synapse', runner: 'GaiaReport', function: 'review_workflow', remote: true)
    @tasker = register(extension: 'tasker', owner: 'Tasker', runner: 'CheckSubtask', function: 'check_subtasks', remote: false)
  end

  def register(extension:, owner:, runner:, function:, remote:)
    namespace = "Legion::Extensions::#{owner}"
    id = Legion::Data::Model::Extension.insert(name: extension, namespace: namespace, exchange: extension)
    runner_id = Legion::Data::Model::Runner.insert(
      extension_id: id, namespace: "#{namespace}::Runners::#{runner}", routing_key: remote ? 'synapse.gaia_report' : nil
    )
    Legion::Data::Model::Function.insert(runner_id: runner_id, name: function, remote_invocable: remote)
  end

  def command(*, exit_code: 0, json: true)
    env = { 'HOME' => @directory, 'TMPDIR' => @directory, 'LEGION_SETTINGS_DIRS' => @config, 'LEGION_DNS_BOOTSTRAP' => 'false' }
    exe = File.expand_path('../../../exe/legionio', __dir__)
    format = json ? '--json' : '--no-color'
    out, err, status = Open3.capture3(env, RbConfig.ruby, exe, 'workflow', 'gaia-review', *, format, '--config-dir', @config, chdir: @directory)
    expect(status.exitstatus).to eq(exit_code), err
    return out unless json

    expect(out.lines.size).to eq(1)
    Legion::JSON.load(out)
  end

  def idle_review(route:, tenant:)
    receipt = Legion::JSON.dump({ success: true, status: 'ready' })
    parent = Legion::Data::Model::Task.insert(function_id: @source, status: 'task.completed', tenant_id: tenant, results: receipt)
    result = Legion::JSON.dump({ success: true, measured: false, checks: [], recoveries: [] })
    task = Legion::Data::Model::Task.insert(
      parent_id: parent, master_id: parent, function_id: @target, relationship_id: route[:relationship_id],
      tenant_id: tenant, status: 'task.completed', payload: 'unpublished input', results: result
    )
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.insert(
      synapse_id: route[:synapse_id], task_id: task, target_function: 'review_workflow',
      target_runner_class: 'Legion::Extensions::Synapse::Runners::GaiaReport',
      passed_attention: true, transform_success: true, downstream_outcome: 'success',
      evaluation_key: "task:#{parent}:relationship:#{route[:relationship_id]}:child:0"
    )
    task
  end

  it 'distinguishes missing enrollment, no evidence and an idle review in the configured tenant without writes', :review_history do
    expect(command('--history')).to include(evidence: 'not_enrolled', review_count: 0, challenge_count: 0)
    route = command('--enable')
    approved = idle_review(route: route, tenant: 'first')
    idle_review(route: route, tenant: 'second')
    before = @db.fetch('PRAGMA data_version').single_value
    expect(command('--history')).to include(evidence: 'no_evidence', eligible_workflow_count: 0, reviews: [], challenges: [])

    File.write(File.join(@config, 'tenant.json'), Legion::JSON.dump({ data: { tenant_id: 'first' } }))
    history = command('--history')
    expect(history).to include(status: 'enabled', changed: false, eligible_workflow_count: 0, review_count: 1, challenges: [])
    expect(history[:reviews]).to eq([{ task_id: approved, measured: false, check_count: 0, recovery_count: 0 }])
    expect(history).not_to have_key(:after_task_id)
    expect(Legion::JSON.dump(history)).not_to include('unpublished input', 'first', 'second')
    expect(command('--history', '--disable', exit_code: 1)).to include(error: true)
    expect(@db.fetch('PRAGMA data_version').single_value).to eq(before)
    expect(File).not_to exist(@local)
  end

  it 'counts eligible independent workflows separately from reviews and suggests only explicit enrollment', :review_history do
    command('--enable')
    source = register(extension: 'orders', owner: 'Orders', runner: 'Jobs', function: 'collect', remote: false)
    report = Legion::Data::Model::Function.first(id: @target)
    action = Legion::Data::Model::Function.insert(runner_id: report[:runner_id], name: 'gaia_summary', remote_invocable: true)
    edge = Legion::Data::Model::Relationship.insert(trigger_id: source, action_id: action, active: true, allow_new_chains: true)
    attrs = { source_function_id: source, target_function_id: action, relationship_id: edge, origin: 'explicit', status: 'active' }
    hint = 'extensions.synapse.crystallize.relationship_ids'
    expect(command('--status')).to include(status: 'enabled', eligible_workflow_count: 0)
    expect(command('--history', json: false)).to include('Eligible independent workflows: 0', hint)

    Legion::Extensions::Synapse::Data::Model::Synapse.insert(attrs)
    expect(command('--history')).to include(eligible_workflow_count: 1, review_count: 0, evidence: 'no_evidence')
    expect(command('--status', json: false)).not_to include(hint)
    Legion::Data::Model::Function.where(id: action).update(tenant_id: 'separate')
    expect(command('--status')).to include(eligible_workflow_count: 0)
    Legion::Data::Model::Function.where(id: action).update(tenant_id: nil)
    Legion::Extensions::Synapse::Data::Model::Synapse.insert(attrs.merge(status: 'dampened'))
    expect(command('--history')).to include(eligible_workflow_count: 0, review_count: 0)
  end

  it 'keeps the original delivery distinct from its prediction grade and any later recovery', :review_history do
    route = command('--enable')
    reader = Legion::Workflow::GaiaReview.new(mode: :history)
    client = double('Synapse', relationship_status: { success: true, enrolled: true, synapse_id: route.fetch(:synapse_id) })
    allow(reader).to receive(:synapse_client).and_return(client)
    allow(reader).to receive(:configured_tenant).and_return('scope')
    allow(reader).to receive(:eligible_workflow_count).and_return(1)
    finding = { review_task_id: 9, synapse_id: 3, relationship_id: 6, proposal_id: 12, challenge_verdict: 'support' }
    forecast = finding.merge(predicted_outcome: 'failed')
    correct = forecast.merge(challenge_id: 1, challenge_outcome: 'correct', observed_outcome: 'failed', recovery_id: 25)
    checks = [
      forecast.merge(challenge_id: 2, challenge_outcome: 'incorrect', observed_outcome: 'success'),
      forecast.merge(challenge_id: 3),
      finding.merge(challenge_id: 4, challenge_outcome: 'correct'),
      forecast.merge(challenge_id: 5, challenge_outcome: 'incorrect', observed_outcome: 'failed'),
      forecast.merge(challenge_id: 6, observed_outcome: 'success'),
      finding.merge(challenge_id: 7, predicted_outcome: 'private details'),
      forecast.merge(challenge_id: 8, challenge_outcome: 'correct', observed_outcome: 'private details'),
      forecast.merge(challenge_id: 9, review_task_id: 10)
    ]
    report = { reviews: [{ task_id: 9, measured: true, check_count: 7, recovery_count: 1 }], checks: checks, recoveries: [correct] }
    expect(reader).to receive(:verified_history).with(client: client, tenant: 'scope').and_return(report)
    history = reader.call
    expect(history).to include(changed: false, challenge_count: 8)
    challenges = history[:challenges].to_h { |row| [row[:challenge_id], row] }
    expect(challenges[1]).to include(predicted_outcome: 'failed', observed_outcome: 'failed', grade: 'correct')
    expect(challenges[1]).not_to have_key(:recovery_id)
    expect(challenges[2]).to include(predicted_outcome: 'failed', observed_outcome: 'success', grade: 'incorrect')
    expect(challenges[3]).to include(predicted_outcome: 'failed', grade: nil)
    expect(challenges[3]).not_to have_key(:observed_outcome)
    expect(challenges[4]).to eq(review_task_id: 9, synapse_id: 3, relationship_id: 6, proposal_id: 12, challenge_id: 4, verdict: 'support', grade: 'correct')
    expect(challenges.values_at(5, 6, 7, 8)).to all(satisfy { |row| row.slice(:predicted_outcome, :observed_outcome).empty? })
    expect(challenges).not_to have_key(9)
  end

  it 'enrolls one explicit ready-goal edge and preserves the relationship and learned state across disable and enable' do
    tables = @db.tables.sort
    prior = Legion::Data::Model::Task.insert(function_id: @source, status: 'task.completed')
    Legion::Data::Model::Task.insert(function_id: @target, status: 'task.completed')
    manual_id = Legion::Data::Model::Relationship.insert(name: 'operator', trigger_id: @tasker, action_id: @target)
    manual = Legion::Data::Model::Relationship.first(id: manual_id).values
    expect(command('--dry-run')).to include(status: 'absent', action: 'create', dry_run: true, changed: false)
    expect(Legion::Data::Model::Relationship.count).to eq(1)
    expect(Legion::Extensions::Synapse::Data::Model::Synapse).to be_empty

    results = Array.new(2) { Concurrent::Promises.future { command('--enable') } }.map(&:value!)
    expect(results.map { |result| result[:changed] }).to contain_exactly(true, false)
    relationship = Legion::Data::Model::Relationship.first(name: 'gaia.workflow.review').values
    expect(relationship).to include(relationship_type: 'synapse_review', trigger_id: @source, action_id: @target,
                                    active: true, allow_new_chains: true, delay: 0, transformation: nil)
    expect(Legion::JSON.load(relationship[:conditions])).to eq(all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }])
    route = Legion::Extensions::Synapse::Data::Model::Synapse.first.values
    expect(route).to include(relationship_id: relationship[:id], origin: 'explicit', source_function_id: @source, target_function_id: @target)
    ids = { relationship_id: relationship[:id], synapse_id: route[:id] }
    expect(results).to all(include(**ids, status: 'enabled', after_task_id: prior))
    expect(Legion::JSON.load(relationship[:options])).to eq(after_task_id: prior)
    Legion::Data::Model::Task.insert(function_id: @source, status: 'task.completed')
    expect(command('--enable')).to include(**ids, changed: false, after_task_id: prior)
    Legion::Extensions::Synapse::Data::Model::Synapse.where(id: route[:id]).update(confidence: 0.86)
    expect(command('--disable', '--dry-run')).to include(action: 'disable', changed: false)
    expect(command('--status')).to include(**ids, status: 'enabled')
    expect(command('--disable')).to include(status: 'disabled', changed: true, after_task_id: prior)
    expect(Legion::Data::Model::Relationship.first(id: relationship[:id])[:active]).to be(false)
    disabled = Legion::Data::Model::Task.insert(function_id: @source, status: 'task.completed')
    expect(command('--enable', '--dry-run')).to include(status: 'disabled', changed: false, after_task_id: prior)
    expect(command).to include(**ids, status: 'disabled', changed: false, after_task_id: prior)
    expect(command('--enable')).to include(**ids, status: 'enabled', changed: true, after_task_id: disabled)
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.naked.all).to eq([route.merge(confidence: 0.86)])
    expect(Legion::Data::Model::Relationship.order(:id).naked.all).to eq([manual, relationship.merge(options: Legion::JSON.dump({ after_task_id: disabled }))])
    expect(@db.tables.sort).to eq(tables)
    expect(File).not_to exist(@local)
  end

  it 'rejects malformed activation metadata without replacing it or creating another route' do
    expect(command('--enable')).to include(after_task_id: 0)
    malformed = Legion::JSON.dump({ after_task_id: '0' })
    Legion::Data::Model::Relationship.where(name: 'gaia.workflow.review').update(options: malformed)
    expect(command('--enable', exit_code: 1)).to include(error: true, message: /activation boundary/)
    expect(Legion::Data::Model::Relationship.select_map(:options)).to eq([malformed])
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.count).to eq(1)
  end

  it 'excludes prior work when an existing reserved relationship first receives a Synapse route' do
    ready = Legion::JSON.dump({ all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }] })
    id = Legion::Data::Model::Relationship.insert(
      name: 'gaia.workflow.review', relationship_type: 'synapse_review', trigger_id: @source,
      action_id: @target, allow_new_chains: true, active: true, conditions: ready
    )
    prior = Legion::Data::Model::Task.insert(function_id: @source, status: 'task.completed')
    expect(command('--enable')).to include(action: 'enroll', relationship_id: id, after_task_id: prior)
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.select_map(:relationship_id)).to eq([id])
    expect(Legion::Data::Model::Relationship.count).to eq(1)
  end

  it 'enrolls a missing Synapse route once when the active relationship already has the current cutoff' do
    prior = Legion::Data::Model::Task.insert(function_id: @source, status: 'task.completed')
    ready = Legion::JSON.dump({ all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }] })
    relationship = Legion::Data::Model::Relationship.create(
      name: 'gaia.workflow.review', relationship_type: 'synapse_review', trigger_id: @source,
      action_id: @target, allow_new_chains: true, active: true, conditions: ready, options: Legion::JSON.dump({ after_task_id: prior })
    )
    expected = { relationship_id: relationship.id, after_task_id: prior }
    expect(command('--enable', '--dry-run')).to include(**expected, status: 'unenrolled', action: 'enroll', changed: false)
    expect(Legion::Extensions::Synapse::Data::Model::Synapse).to be_empty

    installed = command('--enable')
    expect(installed).to include(**expected, status: 'enabled', action: 'enroll', changed: true)
    expect(command('--enable')).to include(**expected, synapse_id: installed[:synapse_id], action: 'unchanged', changed: false)
    expect(Legion::Data::Model::Relationship.naked.all).to eq([relationship.values])
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.select_map(:relationship_id)).to eq([relationship.id])
  end

  it 'rejects conflicting operations, changed permissions and unrelated relationships without enabling work' do
    expect(command('--enable', '--status', exit_code: 1)).to include(error: true)
    Legion::Data::Model::Function.where(id: @source).update(remote_invocable: true)
    expect(command('--enable', exit_code: 1)).to include(error: true, message: /local only/)
    Legion::Data::Model::Function.where(id: @source).update(remote_invocable: false)
    Legion::Data::Model::Function.where(id: @target).update(remote_invocable: false)
    expect(command('--enable', exit_code: 1)).to include(error: true, message: /remotely callable/)
    Legion::Data::Model::Function.where(id: @target).update(remote_invocable: true)
    Legion::Data::Model::Relationship.insert(name: 'operator', trigger_id: @source, action_id: @target, active: false)
    expect(command('--enable', exit_code: 1)).to include(error: true, message: /different or duplicate/)
    expect(Legion::Data::Model::Relationship.naked.all).to contain_exactly(hash_including(name: 'operator', active: false))
    expect(Legion::Extensions::Synapse::Data::Model::Synapse).to be_empty
  end

  it 'accepts both Synapse bindings and the Tasker queue fallback but rejects a stale prefix without rewriting it' do
    ids = command('--enable').slice(:relationship_id, :synapse_id)
    runner = Legion::Data::Model::Function[@target].runner
    runner.update(queue: 'gaia_report', routing_key: nil)
    expect(command('--enable')).to include(**ids, changed: false)

    runner.update(routing_key: 'lex.synapse.runners.gaia_report')
    expect(command('--status', exit_code: 1)).to include(error: true, message: /Unexpected Synapse review route/)
    runner.extension.update(exchange: 'lex.synapse')
    expect(command('--enable')).to include(**ids, changed: false)

    runner.update(routing_key: 'lex.synapse.runners.report')
    before = @db.fetch('PRAGMA data_version').single_value
    expect(command('--enable', '--dry-run', exit_code: 1)).to include(error: true, message: /Unexpected Synapse review route/)
    expect(command('--enable', exit_code: 1)).to include(error: true, message: /Unexpected Synapse review route/)
    expect(@db.fetch('PRAGMA data_version').single_value).to eq(before)
  end

  it 'accepts shared and matching registrations and preserves a relationship when a tenant differs' do
    target = Legion::Data::Model::Function[@target]
    target.update(tenant_id: 'first')
    expect(command('--enable', exit_code: 1)).to include(error: true, message: /Different tenant/)
    expect(Legion::Data::Model::Relationship).to be_empty

    File.write(File.join(@config, 'tenant.json'), Legion::JSON.dump({ data: { tenant_id: 'first' } }))
    expect(command('--enable')).to include(status: 'enabled', changed: true)
    target.runner.update(tenant_id: 'second')
    before = @db.fetch('PRAGMA data_version').single_value
    expect(command('--disable', exit_code: 1)).to include(error: true, message: /Different tenant/)
    expect(@db.fetch('PRAGMA data_version').single_value).to eq(before)
    target.runner.update(tenant_id: nil)
    Legion::Data::Model::Function[@source].runner.extension.update(tenant_id: 'second')
    expect(command('--enable', exit_code: 1)).to include(error: true, message: /Different tenant/)
    expect(Legion::Data::Model::Relationship.select_map(:active)).to eq([true])
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.count).to eq(1)
  end

  it 'rolls back the new edge when Synapse cannot persist its enrollment' do
    @db.run("CREATE TRIGGER refuse_route BEFORE INSERT ON synapses BEGIN SELECT RAISE(ABORT, 'fixture refusal'); END;")
    expect(command('--enable', exit_code: 1)).to include(error: true)
    expect(Legion::Data::Model::Relationship).to be_empty
    expect(Legion::Extensions::Synapse::Data::Model::Synapse).to be_empty
  end
end
