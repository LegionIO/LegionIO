# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Catalog do
  before { described_class.reset! }

  describe '.register' do
    it 'registers an extension with default state :registered' do
      described_class.register('lex-detect')
      expect(described_class.state('lex-detect')).to eq(:registered)
    end

    it 'accepts a custom initial state' do
      described_class.register('lex-detect', state: :loaded)
      expect(described_class.state('lex-detect')).to eq(:loaded)
    end

    it 'does not overwrite an existing entry' do
      described_class.register('lex-detect', state: :loaded)
      described_class.register('lex-detect', state: :registered)
      expect(described_class.state('lex-detect')).to eq(:loaded)
    end
  end

  describe '.transition' do
    before { described_class.register('lex-detect') }

    it 'transitions to a valid next state' do
      described_class.transition('lex-detect', :loaded)
      expect(described_class.state('lex-detect')).to eq(:loaded)
    end

    it 'updates started_at on transition to :running' do
      described_class.transition('lex-detect', :loaded)
      described_class.transition('lex-detect', :starting)
      described_class.transition('lex-detect', :running)
      entry = described_class.entry('lex-detect')
      expect(entry[:started_at]).to be_a(Time)
    end

    it 'publishes to transport when available' do
      allow(described_class).to receive(:publish_transition)
      described_class.transition('lex-detect', :loaded)
      expect(described_class).to have_received(:publish_transition).with(lex_name: 'lex-detect', new_state: :loaded)
    end

    it 'persists to Data::Local when available' do
      allow(described_class).to receive(:persist_transition)
      described_class.transition('lex-detect', :loaded)
      expect(described_class).to have_received(:persist_transition).with(lex_name: 'lex-detect', new_state: :loaded)
    end

    it 'publishes a raw catalog event instead of using function-backed dynamic messages' do
      exchange = instance_double('Legion::Transport::Exchange', publish: true)
      exchange_class = class_double('Legion::Transport::Exchange', new: exchange)
      connection = class_double('Legion::Transport::Connection', session_open?: true)
      stub_const('Legion::Transport::Exchange', exchange_class)
      stub_const('Legion::Transport::Connection', connection)

      allow(described_class).to receive(:persist_transition)

      described_class.transition('lex-detect', :loaded)

      expect(exchange_class).to have_received(:new).with('legion.catalog')
      expect(exchange).to have_received(:publish).with(
        kind_of(String),
        routing_key:  'legion.catalog.lex-detect.loaded',
        content_type: 'application/json',
        persistent:   true
      )
    end
  end

  describe '.loaded?' do
    it 'returns false for unregistered extensions' do
      expect(described_class.loaded?('lex-nonexistent')).to be false
    end

    it 'returns true when state is :loaded or beyond' do
      described_class.register('lex-detect', state: :loaded)
      expect(described_class.loaded?('lex-detect')).to be true
    end

    it 'returns false when state is :registered' do
      described_class.register('lex-detect')
      expect(described_class.loaded?('lex-detect')).to be false
    end
  end

  describe '.running?' do
    it 'returns true only when state is :running' do
      described_class.register('lex-detect', state: :running)
      expect(described_class.running?('lex-detect')).to be true
    end

    it 'returns false for :loaded' do
      described_class.register('lex-detect', state: :loaded)
      expect(described_class.running?('lex-detect')).to be false
    end
  end

  describe '.all' do
    it 'returns all registered extensions' do
      described_class.register('lex-detect')
      described_class.register('lex-node')
      expect(described_class.all.keys).to contain_exactly('lex-detect', 'lex-node')
    end
  end

  describe '.reset!' do
    it 'clears all entries' do
      described_class.register('lex-detect')
      described_class.reset!
      expect(described_class.all).to be_empty
    end
  end

  describe 'graceful degradation' do
    it 'does not raise when transport is unavailable' do
      described_class.register('lex-detect')
      expect { described_class.transition('lex-detect', :loaded) }.not_to raise_error
    end

    it 'does not raise when Data::Local is unavailable' do
      described_class.register('lex-detect')
      expect { described_class.transition('lex-detect', :loaded) }.not_to raise_error
    end
  end

  describe '.flush_persisted_transitions' do
    let(:database) { Sequel.sqlite }
    let(:extra) { Sequel.sqlite }
    let(:migrations) { File.expand_path('../../../lib/legion/data/local_migrations', __dir__) }

    before do
      Sequel::Migrator.run(database, migrations)
      allow(Legion::Data::Local).to receive_messages(connected?: true, connection: database)
      allow(described_class).to receive(:publish_transition)
      require 'legion/data/models/local/extension_catalog'
      described_class.register('lex-detect')
    end

    after do
      described_class.reset!
      database.disconnect
      extra.disconnect
    end

    it 'registers the host migrations before loading local models' do
      expect(Legion::Data::Local.registered_migrations.fetch(:extension_catalog)).to eq(migrations)
    end

    it 'saves only the latest transition and leaves an unchanged row alone' do
      catalog = Legion::Data::Model::Local::ExtensionCatalog.on(database: database)
      described_class.transition('lex-detect', :loaded)
      described_class.transition('lex-detect', :running)
      described_class.flush_persisted_transitions
      expect(catalog.all).to contain_exactly(hash_including(lex_name: 'lex-detect', state: 'running'))
      catalog.where(lex_name: 'lex-detect').update(updated_at: Time.utc(2020, 1, 1))
      original = catalog.first.fetch(:updated_at)
      described_class.transition('lex-detect', :running)
      described_class.flush_persisted_transitions
      expect(catalog.first[:updated_at]).to eq(original)
      described_class.transition('lex-detect', :stopped)
      described_class.flush_persisted_transitions
      expect(catalog.first[:state]).to eq('stopped')
    end

    it 'reports missing storage and retries the batch on the correct connection' do
      allow(Legion::Data::Local).to receive(:connection).and_return(extra)
      allow(described_class).to receive(:handle_exception)
      described_class.transition('lex-detect', :loaded)
      described_class.flush_persisted_transitions
      expect(described_class).to have_received(:handle_exception).with(
        a_kind_of(Sequel::DatabaseError), level: :warn, operation: :flush_persisted_transitions
      )
      expect(Legion::Data::Model::Local::ExtensionCatalog.on(database: database).count).to eq(0)

      allow(Legion::Data::Local).to receive(:connection).and_return(database)
      described_class.flush_persisted_transitions
      expect(Legion::Data::Model::Local::ExtensionCatalog.on(database: database).first[:state]).to eq('loaded')
    end

    it 'neither reads nor writes the first store after a reconnect' do
      Sequel::Migrator.run(extra, migrations)
      described_class.transition('lex-detect', :loaded)
      described_class.flush_persisted_transitions
      allow(Legion::Data::Local).to receive(:connection).and_return(extra)
      described_class.transition('lex-detect', :stopped)
      described_class.flush_persisted_transitions
      expect(Legion::Data::Model::Local::ExtensionCatalog.on(database: database).first[:state]).to eq('loaded')
      expect(Legion::Data::Model::Local::ExtensionCatalog.on(database: extra).first[:state]).to eq('stopped')
    end
  end
end
