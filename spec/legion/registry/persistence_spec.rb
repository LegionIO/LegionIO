# frozen_string_literal: true

require 'spec_helper'
require 'legion/registry'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Registry::Persistence do
  let(:entry) { Legion::Registry::Entry.new(name: 'lex-test', description: 'Test extension') }

  it 'does not query or persist before shared models load' do
    allow(Legion::Data::Models).to receive(:loaded_models).and_return([])
    expect(described_class.data_available?).to be(false)
    expect(described_class.load_from_db).to eq(0)
    expect(described_class.persist(entry: entry)).to be(false)
    expect(described_class.persist(entry)).to be(false)
  end

  it 'rejects missing or contradictory entries before attempting persistence' do
    expect { described_class.persist }.to raise_error(ArgumentError, 'entry is required')
    expect { described_class.persist(entry, entry: entry.dup) }.to raise_error(ArgumentError, 'provide the entry only once')
  end

  it 'reports a database error and returns false' do
    allow(described_class).to receive(:data_available?).and_return(true)
    allow(described_class).to receive(:persistence_attrs).and_raise(Sequel::DatabaseError, 'offline')
    allow(described_class).to receive(:handle_exception)

    expect(described_class.persist(entry: entry)).to be(false)
    expect(described_class).to have_received(:handle_exception).with(
      a_kind_of(Sequel::DatabaseError), level: :warn, operation: :persist_registry_entry, name: 'lex-test'
    )
  end

  # Run the published Data migrations and model loader in a separate process
  # so their global model bindings cannot escape into unrelated examples.
  it 'inserts, updates and restores real registry rows without changing their review state' do
    script = <<~RUBY
      require 'legion/logging'
      require 'legion/settings'
      require 'legion/registry'
      require 'legion/json'

      Legion::Logging.setup(log_file: File::NULL, level: 'fatal', log_stdout: false)
      Legion::Settings[:data][:adapter] = 'sqlite'
      Legion::Settings[:data][:dev_mode] = true
      Legion::Settings[:data][:creds] = { database: 'registry.db' }
      Legion::Settings[:data][:migrations][:auto_migrate] = true
      Legion::Data.setup_global
      begin
        first = Legion::Registry::Entry.new(name: 'lex-azure-ai', status: :active, description: 'sample')
        second = Legion::Registry::Entry.new(name: 'lex-redis', status: :active)
        updated = Legion::Registry::Entry.new(name: 'lex-azure-ai', status: :deprecated, description: 'changed')
        abort unless Legion::Registry::Persistence.persist(first)
        abort unless Legion::Registry::Persistence.persist(entry: second)
        abort unless Legion::Registry::Persistence.persist(updated)
        count = Legion::Registry::Persistence.load_from_db
        row = Legion::Data::Model::ExtensionRegistry.first(name: 'lex-azure-ai')
        record = Legion::Registry.lookup('lex-azure-ai')
        puts Legion::JSON.dump({
          count: count, name: row[:module_name], description: row[:description], stored: row[:status],
          state: record.status, symbol: record.status.is_a?(Symbol), other: Legion::Registry.lookup('lex-redis').name
        })
      ensure
        Legion::Data.shutdown
      end
    RUBY

    Dir.mktmpdir('legion-registry') do |home|
      env = { 'HOME' => home, 'TMPDIR' => home, 'LEGION_DNS_BOOTSTRAP' => 'false', 'BUNDLE_FROZEN' => 'true',
              'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin", 'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s }
      output, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', script, chdir: home, unsetenv_others: true)
      expect(status).to be_success, error
      expect(Legion::JSON.load(output.lines.last)).to eq(
        count: 2, name: 'Lex::Azure::Ai', description: 'changed', stored: 'deprecated', state: 'deprecated', symbol: true, other: 'lex-redis'
      )
    end
  end
end
