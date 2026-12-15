# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/chat/team_memory'

RSpec.describe Legion::CLI::Chat::TeamMemory do
  before do
    allow(Legion::Settings).to receive(:dig).and_call_original
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:debug)
    allow(Legion::Logging).to receive(:warn)
  end

  describe '.enabled?' do
    it 'returns false by default' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return(nil)
      expect(described_class.enabled?).to be false
    end

    it 'returns true when enabled in settings' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return({ enabled: true })
      expect(described_class.enabled?).to be true
    end
  end

  describe '.sync_add' do
    it 'does nothing when disabled' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return({ enabled: false })
      expect { described_class.sync_add('test entry') }.not_to raise_error
    end

    it 'does nothing when Apollo is not available' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return({ enabled: true })
      hide_const('Legion::Apollo') if defined?(Legion::Apollo)
      expect { described_class.sync_add('test entry') }.not_to raise_error
    end

    it 'calls Apollo.ingest when enabled and available' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return({ enabled: true })
      allow(described_class).to receive(:git_remote_url).and_return('git@github.com:LegionIO/LegionIO.git')

      stub_const('Legion::Apollo', Module.new do
        def self.respond_to?(name, *)
          %i[ingest retrieve].include?(name) || super
        end

        def self.ingest(**) = nil
      end)

      expect(Legion::Apollo).to receive(:ingest).with(hash_including(
                                                        tags:             ['team_memory', 'repo:git@github.com:LegionIO/LegionIO.git'],
                                                        knowledge_domain: 'team_memory'
                                                      ))
      described_class.sync_add('user prefers concise output')
    end
  end

  describe '.retrieve' do
    it 'returns empty array when disabled' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return({ enabled: false })
      expect(described_class.retrieve).to eq([])
    end

    it 'returns empty array when Apollo is not available' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return({ enabled: true })
      hide_const('Legion::Apollo') if defined?(Legion::Apollo)
      expect(described_class.retrieve).to eq([])
    end

    it 'renders entries from the successful Apollo response envelope' do
      allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync)
                                              .and_return({ enabled: true, limit: 5 })
      allow(described_class).to receive(:git_remote_url).and_return('git@example.com:team/repo.git')
      stub_const('Legion::Apollo', Module.new do
        def self.respond_to?(name, *)
          %i[ingest retrieve].include?(name) || super
        end

        def self.retrieve(text:, **)
          raise ArgumentError, 'text must be a String' unless text.is_a?(String)

          { success: true, entries: [{ content: 'Run unit tests before committing.' }] }
        end
      end)

      expect(described_class.load_context).to include('- Run unit tests before committing.')
    end

    {
      asynchronous: { success: true, mode: :async },
      failed:       { success: false, entries: [{ content: 'This failed result must not enter context.' }] },
      empty:        { success: true, entries: [] }
    }.each do |name, result|
      it "leaves context empty for an #{name} Apollo response" do
        allow(Legion::Settings).to receive(:dig).with(:memory, :team_sync).and_return({ enabled: true })
        allow(described_class).to receive(:git_remote_url).and_return('git@example.com:team/repo.git')
        client = Module.new do
          def self.respond_to?(name, *)
            %i[ingest retrieve].include?(name) || super
          end
        end
        client.define_singleton_method(:retrieve) do |text:, **|
          raise ArgumentError, 'text must be a String' unless text.is_a?(String)

          result
        end
        stub_const('Legion::Apollo', client)

        expect(described_class.load_context).to be_nil
      end
    end
  end

  describe '.load_context' do
    it 'returns nil when no team entries' do
      allow(described_class).to receive(:retrieve).and_return([])
      expect(described_class.load_context).to be_nil
    end

    it 'formats entries as markdown' do
      allow(described_class).to receive(:retrieve).and_return(['entry one', 'entry two'])
      context = described_class.load_context
      expect(context).to include('## Team Memory')
      expect(context).to include('- entry one')
      expect(context).to include('- entry two')
    end
  end
end
