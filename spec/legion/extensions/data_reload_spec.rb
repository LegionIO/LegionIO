# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe 'extension migrations and models on reload' do
  it 'uses the replacement catalog and refreshes associations after the extension has migrated' do
    # Keep real Sequel class bindings and the Scheduler entry point isolated
    # from the database and extension fixtures in the rest of the suite.
    program = <<~RUBY
      require 'legion'
      require 'legion/data'
      require 'legion/extensions/scheduler'
      require 'sequel/extensions/migration'
      Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false)

      data = File.join(Gem.loaded_specs.fetch('legion-data').full_gem_path, 'lib/legion/data/migrations')
      first, second = Array.new(2) { Sequel.sqlite(keep_reference: false) }
      [first, second].each { |db| Sequel::Migrator.run(db, data) }
      Sequel::Model.db = first
      Legion::Data::Connection.sequel = first
      require 'legion/data/models/extension'
      scheduler = Legion::Extensions::Scheduler
      scheduler.build_data
      schedule = scheduler::Data::Model::Schedule
      slots = scheduler::Data::Model::ScheduleOccurrence
      row = schedule.create(name: 'first', interval: 300)
      slots.create(schedule_id: row.id, occurrence_key: 'first', scheduled_at: Time.now, recorded_at: Time.now, status: 'schedule.recorded')
      raise 'association missing' unless row.schedule_occurrences.one?

      Legion::Data::Connection.sequel = second
      Sequel::Model.db = second
      begin
        scheduler.build_data
        raise 'stale shared catalog was accepted'
      rescue Sequel::Error => e
        raise unless e.message.include?('shared catalog')
      end
      Legion::Data::Model::Extension.set_dataset(second.from(:extensions))
      scheduler.build_data
      raise 'stale migrator' unless scheduler::Data.migrate_class.db.equal?(second)
      raise 'stale model' unless schedule.db.equal?(second) && schedule.empty? && slots.empty?

      reused = schedule.create(name: 'second', interval: 300)
      raise 'cross-store association' unless reused.id == row.id && reused.schedule_occurrences.empty?

      Legion::Data::Connection.sequel = first
      Sequel::Model.db = first
      Legion::Data::Model::Extension.set_dataset(first.from(:extensions))
      scheduler.build_data
      raise 'old store was changed' unless schedule[row.id].schedule_occurrences.map(&:occurrence_key) == ['first']
      puts 'restored'
    RUBY
    Dir.mktmpdir('extension-db-', File.expand_path('../../../tmp', __dir__)) do |directory|
      env = { 'HOME' => directory, 'TMPDIR' => directory, 'LEGION_DNS_BOOTSTRAP' => 'false',
              'LEGION_SETTINGS_DIRS' => directory, 'LEGION_MODE' => 'lite' }
      out, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', program, chdir: directory)
      expect(status).to be_success, error
      expect(out.lines.last&.strip).to eq('restored')
    end
  end
end
