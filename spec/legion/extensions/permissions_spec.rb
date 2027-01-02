# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Permissions do
  before { described_class.reset! }

  describe '.sandbox_path' do
    it 'returns the default sandbox for an extension' do
      path = described_class.sandbox_path('lex-github')
      expect(path).to eq(File.expand_path('~/.legionio/data/lex-github'))
    end
  end

  describe '.allowed?' do
    it 'always allows sandbox paths' do
      path = File.expand_path('~/.legionio/data/lex-github/cache.json')
      expect(described_class.allowed?('lex-github', path, :read)).to be true
    end

    it 'denies paths outside sandbox by default' do
      expect(described_class.allowed?('lex-github', '/etc/passwd', :read)).to be false
    end

    it 'denies access to ~/.ssh even if explicitly approved' do
      described_class.approve('lex-github', File.expand_path('~/.ssh/'), :read)
      expect(described_class.allowed?('lex-github', File.expand_path('~/.ssh/id_rsa'), :read)).to be false
    end

    it 'denies access to ~/.gnupg' do
      expect(described_class.allowed?('lex-github', File.expand_path('~/.gnupg/private-keys'), :read)).to be false
    end

    it 'denies access to ~/.aws/credentials' do
      expect(described_class.allowed?('lex-github', File.expand_path('~/.aws/credentials'), :read)).to be false
    end

    it 'allows paths matching auto-approve globs' do
      described_class.add_auto_approve('lex-github', ['/Users/test/repos/**'])
      expect(described_class.allowed?('lex-github', '/Users/test/repos/myapp/README.md', :read)).to be true
    end

    it 'reads the active extension namespace and does not apply a sibling rule' do
      overrides = { extensions: { agentic: { memory: { permissions: { auto_approve: ['/project/**'] } } } } }
      Legion::Settings.with_overlay(overrides) do
        expect(described_class.allowed?('lex-agentic-memory', '/project/notes.md', :read)).to be(true)
        expect(described_class.allowed?('lex-agentic-social', '/project/notes.md', :read)).to be(false)
      end
      expect(described_class.allowed?('lex-agentic-memory', '/project/notes.md', :read)).to be(false)
    end

    it 'does not grant access for malformed approval lists' do
      overrides = { extensions: { sample: { permissions: { auto_approve: '/project/**' } } } }
      Legion::Settings.with_overlay(overrides) do
        expect(described_class.allowed?('lex-sample', '/project/notes.md', :read)).to be(false)
      end
    end

    it 'allows explicitly approved paths' do
      described_class.approve('lex-github', '/var/log/github/', :read)
      expect(described_class.allowed?('lex-github', '/var/log/github/app.log', :read)).to be true
    end
  end

  describe '.approve and .deny' do
    it 'persists changed approval on the active local connection without duplicating a row' do
      database = Sequel.sqlite
      Sequel::Migrator.run(database, File.expand_path('../../../lib/legion/data/local_migrations', __dir__))
      allow(Legion::Data::Local).to receive_messages(connected?: true, connection: database)
      described_class.approve('lex-github', '/tmp/project/', :read)
      permissions = Legion::Data::Model::Local::ExtensionPermission.on(database: database)
      expect(permissions.first[:approved]).to be(true)
      described_class.deny('lex-github', '/tmp/project/', :read)
      expect(permissions.all).to contain_exactly(
        hash_including(lex_name: 'lex-github', path: '/tmp/project/', access_type: 'read', approved: false)
      )
    ensure
      database&.disconnect
    end

    it 'stores approval' do
      described_class.approve('lex-github', '/tmp/test/', :write)
      expect(described_class.approved?('lex-github', '/tmp/test/', :write)).to be true
    end

    it 'stores denial' do
      described_class.deny('lex-github', '/tmp/test/', :write)
      expect(described_class.approved?('lex-github', '/tmp/test/', :write)).to be false
    end
  end

  describe '.declared_paths' do
    it 'returns empty arrays for unknown extensions' do
      result = described_class.declared_paths('lex-unknown')
      expect(result).to eq({ read_paths: [], write_paths: [] })
    end
  end
end
