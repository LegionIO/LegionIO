# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/workflow_command'
require 'legion/json'
require 'open3'
require 'rbconfig'
require 'sequel'
require 'sequel/extensions/migration'
require 'tmpdir'

RSpec.describe Legion::CLI::Workflow, 'github-eval' do
  let(:repository) { 'LegionIO/legion-data' }

  around do |example|
    Dir.mktmpdir('github-eval-', File.expand_path('../../../tmp', __dir__)) do |directory|
      @directory = directory
      @database = File.join(directory, 'shared.sqlite3')
      @config = File.join(directory, 'settings')
      Dir.mkdir(@config)
      File.write(File.join(directory, '.legionio.env'), '')
      Sequel.sqlite(@database, keep_reference: false) do |db|
        @db = db
        example.run
      end
    end
  end

  before do
    data = File.join(Gem.loaded_specs.fetch('legion-data').full_gem_path, 'lib/legion/data/migrations')
    Sequel::Migrator.run(@db, data)
    %w[github scheduler synapse].each do |extension|
      path = Gem.loaded_specs.fetch("lex-#{extension}").full_gem_path
      Sequel::Migrator.run(@db, File.join(path, "lib/legion/extensions/#{extension}/data/migrations"), table: :"schema_#{extension}")
    end
    stub_const('Legion::Data::Model', Module.new)
    stub_const('Legion::Extensions::Synapse::Data::Model', Module.new)
    stub_const('Legion::Extensions::Scheduler::Data::Model', Module.new)
    previous = Sequel::Model.instance_variable_get(:@db)
    begin
      Sequel::Model.db = @db
      %w[extension function runner relationship task].each { |name| load "legion/data/models/#{name}.rb" }
      %w[synapse synapse_signal].each { |name| load "legion/extensions/synapse/data/models/#{name}.rb" }
      %w[schedule schedule_occurrence].each { |name| load "legion/extensions/scheduler/data/models/#{name}.rb" }
    ensure
      Sequel::Model.db = previous
    end

    @source = register(name: 'github', owner: 'Github', runner: 'TechnicalEvents', method: 'collect', prefix: 'lex.github.runners.technical_events')
    @target = register(name: 'eval_canary', owner: 'Eval::Canary', runner: 'Technical', method: 'evaluate_change', prefix: 'lex.eval.canary.runners.technical')
    register(name: 'scheduler', owner: 'Scheduler', runner: 'Schedule', method: 'schedule_tasks')
    register(name: 'tasker', owner: 'Tasker', runner: 'CheckSubtask', method: 'check_subtasks')
    configure
  end

  def register(name:, owner:, runner:, method:, prefix: nil)
    namespace = "Legion::Extensions::#{owner}"
    id = Legion::Data::Model::Extension.insert(name: name, namespace: namespace, exchange: prefix ? prefix.partition('.runners.').first : name)
    runner_id = Legion::Data::Model::Runner.insert(extension_id: id, namespace: "#{namespace}::Runners::#{runner}", routing_key: prefix)
    Legion::Data::Model::Function.insert(runner_id: runner_id, name: method, remote_invocable: !prefix.nil?)
  end

  def configure(repositories: [repository], interval: 120, enabled: true, tenant: 'one', overlap: nil)
    data = { adapter: 'sqlite', creds: { database: @database }, local: { enabled: false }, tenant_id: tenant }
    feed = { enabled: enabled, only: true, repositories: repositories, interval_seconds: interval }
    feed[:overlap_policy] = overlap if overlap
    extensions = { github: { technical_events: feed }, eval: { canary: { enabled: true } } }
    File.write(File.join(@config, 'workflow.json'), Legion::JSON.dump({ data: data, extensions: extensions }))
  end

  def command(*, exit_code: 0)
    env = { 'HOME' => @directory, 'TMPDIR' => @directory, 'LEGION_SETTINGS_DIRS' => @config, 'LEGION_DNS_BOOTSTRAP' => 'false' }
    exe = File.expand_path('../../../exe/legionio', __dir__)
    out, err, status = Open3.capture3(env, RbConfig.ruby, exe, 'workflow', 'github-eval', *, '--json', '--config-dir', @config, chdir: @directory)
    expect(status.exitstatus).to eq(exit_code), err
    expect(out.lines.size).to eq(1)
    Legion::JSON.load(out)
  end

  it 'previews without writes, installs each configured schedule once and leaves other workflows intact' do
    untouched = Legion::Data::Model::Relationship.create(trigger_id: @target, action_id: @source, name: 'ordinary', active: true)
    original = untouched.values.dup
    configure(repositories: [repository, 'LegionIO/LEGION-DATA', 'LegionIO/legion-settings'])
    expect(command('--dry-run')).to include(action: 'create', changed: false, dry_run: true)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(0)
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.count).to eq(0)
    expect(Legion::Data::Model::Relationship.count).to eq(1)

    installed = command('--enable')
    expect(installed).to include(status: 'enabled', changed: true, trigger_id: @source, action_id: @target)
    expect(installed[:schedules].size).to eq(2)
    expect(command('--enable')).to include(changed: false, relationship_id: installed[:relationship_id], synapse_id: installed[:synapse_id])
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.count).to eq(1)
    expect(Legion::Data::Model::Relationship.count).to eq(2)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(2)

    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[installed[:schedules].first[:schedule_id]]
    expect(Legion::JSON.load(schedule.payload)).to eq(repository: repository)
    expect(Legion::JSON.load(schedule.context)).to eq(tenant_id: 'one')
    expect(schedule.overlap_policy).to eq('allow_one_stale')
    configure(interval: 300)
    expect(command('--enable')[:schedules].map { |row| row[:action] }).to eq(%w[reschedule disable])
    expect(schedule.refresh.interval).to eq(300)
    expect(command('--disable')).to include(status: 'disabled', changed: true)
    expect(command('--disable')).to include(changed: false)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule.where(active: true)).to be_empty
    expect(untouched.refresh.values).to eq(original)
  end

  it 'upgrades only the managed overlap policy on explicit enable and leaves the old poll visible' do
    installed = command('--enable')
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[installed[:schedules].first[:schedule_id]]
    schedule.update(overlap_policy: 'forbid')
    original = schedule.values.dup
    waiting = poll(schedule_id: schedule.id, status: 'task.queued')
    plan = command('--enable', '--dry-run')[:schedules].first
    expect(plan).to include(action: 'reschedule', overlap_policy: 'forbid', planned_overlap_policy: 'allow_one_stale')
    expect(schedule.refresh.values).to eq(original)
    expect(command('--enable')[:schedules].first).to include(action: 'reschedule', overlap_policy: 'allow_one_stale')
    expect(schedule.refresh.values.except(:overlap_policy, :lock_version, :updated)).to eq(original.except(:overlap_policy, :lock_version, :updated))
    expect(command('--enable')).to include(changed: false, relationship_id: installed[:relationship_id])
    latest = poll(schedule_id: schedule.id, status: 'task.completed')
    expect(command('--history')[:schedules].first).to include(queued_poll_ids: [waiting], poll_task_id: latest)
    expect(Legion::Data::Model::Task[waiting].status).to eq('task.queued')
    configure(overlap: 'allow')
    expect(command('--enable', exit_code: 1)).to include(error: true)
    expect(schedule.refresh.overlap_policy).to eq('allow_one_stale')
    configure(overlap: 'forbid')
    expect(command('--enable')[:schedules].first).to include(action: 'reschedule', overlap_policy: 'forbid')
    expect(command('--enable')).to include(changed: false)
  end

  it 'refuses an inactive destination, a disabled source and conflicting command flags' do
    configure(enabled: false)
    expect(command('--enable', exit_code: 1)).to include(error: true)
    configure
    Legion::Data::Model::Function[@target].update(remote_invocable: false)
    expect(command('--enable', exit_code: 1)).to include(error: true)
    expect(command('--enable', '--disable', exit_code: 1)).to include(error: true)
    expect(Legion::Data::Model::Relationship.count).to eq(0)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(0)
  end

  it 'accepts a positive issue limit only on history and preserves the default behavior when omitted' do
    expect(command('--enable', '--limit', '2', exit_code: 1)).to include(error: true)
    expect(command('--history', '--limit', '0', exit_code: 1)).to include(error: true)
    expect(command('--history', '--limit', '1.5', exit_code: 1)).to include(error: true)
    expect(Legion::Data::Model::Relationship.count).to eq(0)
    expect(command('--history', '--limit', '20')).to eq(command('--history'))
  end

  it 'refuses a foreign schedule before adopting a route or changing an unrelated job' do
    other = Legion::Extensions::Scheduler::Data::Model::Schedule.create(name: 'manual', function_id: @source, interval: 37)
    original = other.values.dup
    expect(command('--enable', exit_code: 1)).to include(error: true)
    expect(other.refresh.values).to eq(original)
    expect(Legion::Data::Model::Relationship.count).to eq(0)
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.count).to eq(0)
  end

  it 'retains scoped evaluation evidence after a skipped poll and will not reassign the schedule to a different tenant' do
    installed = command('--enable')
    schedule_id = installed[:schedules].first[:schedule_id]
    parent = poll(schedule_id: schedule_id, status: 'task.completed')
    child = Legion::Data::Model::Task.insert(parent_id: parent, master_id: parent, tenant_id: 'one', function_id: @target,
                                             relationship_id: installed[:relationship_id], status: 'task.failed', results: 'internal details')
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.insert(synapse_id: installed[:synapse_id], task_id: child, downstream_outcome: 'failed',
                                                                   passed_attention: true, transform_success: true)
    idle = poll(schedule_id: schedule_id, status: 'task.skipped')
    history = command('--history')
    expect(history[:schedules].first).to include(poll_task_id: idle, poll_status: 'task.skipped', source_task_id: parent,
                                                 evaluation_task_id: child, evaluation_status: 'task.failed', outcome: 'failed')
    expect(history.fetch(:issue_reviews)[:reviews]).to be_empty
    expect(Legion::JSON.dump(history)).not_to include('internal details')
    expect(command('--disable')).to include(status: 'disabled')
    expect(command('--history').fetch(:issue_reviews)).to include(available: false, reason: 'not_enabled', reviews: [])
    configure(tenant: 'two')
    expect(command('--enable', exit_code: 1)).to include(error: true)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(1)
  end

  def poll(schedule_id:, status:)
    id = Legion::Data::Model::Task.insert(function_id: @source, tenant_id: 'one', status: status)
    Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.insert(
      schedule_id: schedule_id, occurrence_key: "slot-#{id}", scheduled_at: Time.now, task_id: id, recorded_at: Time.now, status: status
    )
    id
  end
end
