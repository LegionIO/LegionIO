# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe 'extension migrations and models on reload' do
  it 'retains native Lex identities and Host entry policy after reopening the registered catalog' do
    program = <<~RUBY
        begin
        require 'legion'
        require 'legion/data'
        require 'legion/cli'
        require 'legion/extensions/lex'
        require 'sequel/extensions/migration'
        Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false)
        Legion::Settings.get.load_module_settings(extensions: { lex: Legion::Extensions::Lex.default_settings })
        raise 'released Lex fixture required' unless Gem.loaded_specs.fetch('lex-lex').version >= Gem::Version.new('0.3.8')
        module Legion::Extensions::Http
          module Runners
            module Request
              extend Legion::Extensions::Definitions
              def self.get(url:, timeout: nil, **) = { success: true, url: url, timeout: timeout }
              def self.post(url:, body:, **) = { success: true, url: url, body: body }
            end
            module Health
              def self.check(endpoint:, **) = { success: true, endpoint: endpoint }
            end
          end
        end
        module Legion::Extensions::Service
          module Nested
            module Runners
              module Request
                extend Legion::Extensions::Definitions
                definition(:ping, remote_invocable: false)
                def self.get(path:, **) = { success: true, path: path }
                def self.ping(**) = { success: true }
              end
            end
          end
        end
        ordinary = {
          request: { extension_name: 'http', extension_class: 'Legion::Extensions::Http', runner_class: 'Legion::Extensions::Http::Runners::Request',
                     class_methods: { get: { args: [%i[keyreq url], %i[key timeout]] }, post: { args: [%i[keyreq url], %i[keyreq body]] } } },
          health: { extension_name: 'http', extension_class: 'Legion::Extensions::Http', runner_class: 'Legion::Extensions::Http::Runners::Health',
                    class_methods: { check: { args: [%i[keyreq endpoint]] } } }
        }
        nested = { request: {
          extension_name: 'service_nested', extension_class: 'Legion::Extensions::Service::Nested', settings_path: %i[service nested],
          runner_name: 'request', runner_class: 'Legion::Extensions::Service::Nested::Runners::Request', remote_invocable: true,
          routing_key: 'lex.service.nested.runners.request',
          class_methods: { get: { args: [%i[keyreq path], %i[keyrest **]], remote_invocable: true }, ping: { args: [], remote_invocable: false } }
        } }
        batch = Legion::JSON.load(Legion::JSON.dump([ordinary, nested]))
        path = File.join(Dir.pwd, 'registration.sqlite')
        migrations = File.join(Gem.loaded_specs.fetch('legion-data').full_gem_path, 'lib/legion/data/migrations')
        database = Sequel.sqlite(path, keep_reference: false)
        Sequel::Migrator.run(database, migrations)
        Legion::Data::Connection.sequel = database
        Legion::Data.load_models
        models = [Legion::Data::Model::Extension, Legion::Data::Model::Runner, Legion::Data::Model::Function, Legion::Data::Model::Task]
        receiver = Legion::Extensions::Lex::Runners::Register
        2.times { raise 'registration refused' unless receiver.save(opts: batch)[:success] }
        class << Legion::Transport::Messages::Dynamic
          def new(**) = raise('fixture attempted broker publication')
        end
        command = Legion::CLI::Task.new([], { json: true })
        lookup = ->(name) { command.send(:resolve_target, name, nil) }
        ordinary_target = lookup.call('http.request.get')
        ids = models.first(3).map { |model| model.order(:id).select_map(:id) }
        Legion::Data::Model::Function.where(id: ordinary_target[:function].id).update(active: false)
        Legion::Data::Model::Runner.where(id: ordinary_target[:runner].id).update(queue: 'custom', routing_key: 'custom.route')
        Legion::Data.reload_static_cache
        verify_entry = lambda do
          good = lookup.call('service_nested.request.get')
          bad = lookup.call('http.request.get')
          local = lookup.call('service_nested.request.ping')
          raise 'duplicate owner' unless Legion::Data::Model::Extension.where(namespace: good[:extension][:namespace]).count == 1
          raise 'duplicate runner' unless Legion::Data::Model::Runner.where(extension_id: good[:extension].id, name: 'request').count == 1
          raise 'duplicate function' unless Legion::Data::Model::Function.where(runner_id: good[:runner].id, name: 'get').count == 1
          raise 'namespace changed' unless good[:extension][:namespace] == 'Legion::Extensions::Service::Nested'
          raise 'signature changed' unless good[:function_args] == { path: 'keyreq' }
          raise 'route changed' unless good[:runner][:routing_key] == 'lex.service.nested.runners.request' && good[:extension][:exchange] == 'lex.service.nested'
          raise 'operator destination changed' unless bad[:runner][:queue] == 'custom' && bad[:runner][:routing_key] == 'custom.route'
          entry = Object.new.extend(Legion::Extensions::Helpers::Task)
          before = Legion::Data::Model::Task.count
          rejected = entry.send(:enqueue_registered_task, target: bad, args: { url: 'fixture' }, delay: 1)
          raise 'disabled entry accepted' unless rejected[:error] == 'Task target is inactive'
          rejected = entry.send(:enqueue_registered_task, target: local, args: {}, delay: 1)
          raise 'local-only entry accepted' unless rejected[:error] == 'Function is local only'
          raise 'rejected entry wrote a task' unless Legion::Data::Model::Task.count == before
          accepted = entry.send(:enqueue_registered_task, target: good, args: { path: 'fixture' }, delay: 1)
          task = Legion::Data::Model::Task.where(id: accepted[:task_id]).first
          raise 'eligible entry unavailable' unless accepted[:status] == 'delayed' && task[:function_id] == good[:function].id && task[:status] == 'task.delayed'
          execution = Legion::Runner.run(runner_class: good[:runner][:namespace], function: :get, args: { path: 'fixture' },
                                         generate_task: false, check_subtask: false)
          raise 'registered callable unavailable' unless execution[:status] == 'task.completed' && execution[:result][:path] == 'fixture'
        end
        verify_entry.call
        database.disconnect
        replacement = Sequel.sqlite(path, keep_reference: false)
        Legion::Data::Connection.sequel = replacement
        Legion::Data.load_models
        Legion::Data.reload_static_cache
        raise 'stale model binding' unless models.all? { |model| model.dataset.db.equal?(replacement) }
        raise 'reopened registration refused' unless receiver.save(opts: batch)[:success]
        raise 'registration identities changed' unless models.first(3).map { |model| model.order(:id).select_map(:id) } == ids
        verify_entry.call
        puts 'registration-entry-restored'
      ensure
        replacement&.disconnect
        database&.disconnect
        end
    RUBY

    Dir.mktmpdir('host-registration-', File.expand_path('../../../tmp', __dir__)) do |directory|
      File.write(File.join(directory, '.legionio.env'), '')
      env = { 'HOME' => directory, 'TMPDIR' => directory, 'LEGION_DNS_BOOTSTRAP' => 'false',
              'LEGION_SETTINGS_DIRS' => directory, 'LEGION_MODE' => 'lite' }
      output, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', program, chdir: directory)
      expect(status).to be_success, error
      expect(output.lines.last&.strip).to eq('registration-entry-restored')
    end
  end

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
