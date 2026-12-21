# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions do
  around do |example|
    # Use a fresh loader with the registered host defaults. API examples
    # replace the running loader's entire extensions hash.
    loader = Legion::Settings::Loader.new
    loader.load_module_settings(extensions: Legion::Settings.get.merged_modules.fetch(:extensions))
    Legion::Settings.with_overlay(extensions: loader[:extensions]) { example.run }
  end

  before do
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:warn)
    allow(Legion::Logging).to receive(:debug)
  end

  describe '.group_by_phase' do
    before do
      described_class.instance_variable_set(:@extensions, extensions)
    end

    after do
      described_class.instance_variable_set(:@extensions, nil)
    end

    context 'with identity and default extensions' do
      let(:extensions) do
        [
          { gem_name: 'lex-identity-kerberos', category: :identity, tier: 0 },
          { gem_name: 'lex-identity-ldap',     category: :identity, tier: 0 },
          { gem_name: 'lex-identity-system',   category: :identity, tier: 0 },
          { gem_name: 'lex-http',              category: :core,     tier: 1 },
          { gem_name: 'lex-redis',             category: :core,     tier: 1 },
          { gem_name: 'lex-agentic-memory',    category: :agentic,  tier: 4 }
        ]
      end

      it 'groups identity extensions into phase 0' do
        phases = described_class.send(:group_by_phase)
        identity_phase = phases.find { |num, _| num == 0 }
        expect(identity_phase).not_to be_nil
        names = identity_phase.last.map { |e| e[:gem_name] }
        expect(names).to contain_exactly('lex-identity-kerberos', 'lex-identity-ldap', 'lex-identity-system')
      end

      it 'groups non-identity extensions into phase 1' do
        phases = described_class.send(:group_by_phase)
        main_phase = phases.find { |num, _| num == 1 }
        expect(main_phase).not_to be_nil
        names = main_phase.last.map { |e| e[:gem_name] }
        expect(names).to contain_exactly('lex-http', 'lex-redis', 'lex-agentic-memory')
      end

      it 'returns phases sorted by phase number (0 before 1)' do
        phases = described_class.send(:group_by_phase)
        expect(phases.map(&:first)).to eq([0, 1])
      end
    end

    context 'with no identity extensions' do
      let(:extensions) do
        [
          { gem_name: 'lex-http',  category: :core, tier: 1 },
          { gem_name: 'lex-redis', category: :core, tier: 1 }
        ]
      end

      it 'has no phase 0' do
        phases = described_class.send(:group_by_phase)
        identity_phase = phases.find { |num, _| num == 0 }
        expect(identity_phase).to be_nil
      end

      it 'puts everything in phase 1' do
        phases = described_class.send(:group_by_phase)
        expect(phases.size).to eq(1)
        expect(phases.first.first).to eq(1)
      end
    end

    context 'with default category extensions' do
      let(:extensions) do
        [
          { gem_name: 'lex-custom-thing', category: :default, tier: 5 }
        ]
      end

      it 'assigns default category to phase 1' do
        phases = described_class.send(:group_by_phase)
        expect(phases.first.first).to eq(1)
      end
    end
  end

  describe '.hook_extensions' do
    let(:lex_llm) { { gem_name: 'lex-llm', category: :default, tier: 5 } }
    let(:lex_llm_openai) { { gem_name: 'lex-llm-openai', category: :default, tier: 5 } }
    let(:lex_llm_ollama) { { gem_name: 'lex-llm-ollama', category: :default, tier: 5 } }
    let(:lex_http) { { gem_name: 'lex-http', category: :core, tier: 1 } }
    let(:lex_identity) { { gem_name: 'lex-identity-system', category: :identity, tier: 0 } }

    before do
      allow(described_class).to receive(:find_extensions)
      allow(described_class).to receive(:transition_loaded_extensions)
      allow(described_class).to receive(:load_yaml_agents)
      allow(described_class).to receive(:reset_runtime_handles!)
      allow(Legion::Extensions::Catalog).to receive(:flush_persisted_transitions)
    end

    it 'loads lex-llm before lex-llm provider extensions and normal phases' do
      phases = [
        [0, [lex_identity]],
        [1, [lex_llm_openai, lex_http, lex_llm, lex_llm_ollama]]
      ]
      loaded_phases = []

      allow(described_class).to receive(:group_by_phase).and_return(phases)
      allow(described_class).to receive(:load_phase_extensions) do |phase_name, entries|
        loaded_phases << [phase_name, entries.map { |entry| entry[:gem_name] }]
      end
      allow(described_class).to receive(:hook_phase_actors)

      described_class.hook_extensions

      expect(loaded_phases).to eq(
        [
          [0, ['lex-identity-system']],
          [:llm_base, ['lex-llm']],
          [:llm_extensions, %w[lex-llm-ollama lex-llm-openai]],
          [1, ['lex-http']]
        ]
      )
    end

    it 'keeps normal phase loading unchanged when no lex-llm gems are discovered' do
      phases = [
        [0, [lex_identity]],
        [1, [lex_http]]
      ]
      loaded_phases = []

      allow(described_class).to receive(:group_by_phase).and_return(phases)
      allow(described_class).to receive(:load_phase_extensions) do |phase_name, entries|
        loaded_phases << [phase_name, entries.map { |entry| entry[:gem_name] }]
      end
      allow(described_class).to receive(:hook_phase_actors)

      described_class.hook_extensions

      expect(loaded_phases).to eq(
        [
          [0, ['lex-identity-system']],
          [1, ['lex-http']]
        ]
      )
    end

    it 'loads lex-llm before providers discovered through Bundler' do
      phases = [
        [1, [lex_llm_openai, lex_http, lex_llm, lex_llm_ollama]]
      ]
      loaded_names = []

      allow(described_class).to receive(:group_by_phase).and_return(phases)
      allow(described_class).to receive(:load_phase_extensions) do |_phase_name, entries|
        loaded_names.concat(entries.map { |entry| entry[:gem_name] })
      end
      allow(described_class).to receive(:hook_phase_actors)

      described_class.hook_extensions

      expect(loaded_names.index('lex-llm')).to be < loaded_names.index('lex-llm-openai')
      expect(loaded_names.index('lex-llm')).to be < loaded_names.index('lex-llm-ollama')
    end

    it 'wires local lex-llm provider gems after the base gem in the Gemfile' do
      gemfile = File.read(File.expand_path('../../Gemfile', __dir__))
      base_index = gemfile.index("gem 'lex-llm'")
      provider_list_index = gemfile.index('%w[anthropic azure-foundry bedrock gemini mlx ollama openai vertex vllm]')
      provider_token = ['#', '{provider}'].join
      provider_gem_index = gemfile.index(%(gem "lex-llm-#{provider_token}"))

      expect(base_index).not_to be_nil
      expect(provider_list_index).not_to be_nil
      expect(provider_gem_index).not_to be_nil
      expect(base_index).to be < provider_list_index
      expect(base_index).to be < provider_gem_index
    end

    it 'wires legion-llm for local development when present' do
      gemfile = File.read(File.expand_path('../../Gemfile', __dir__))

      expect(gemfile).to include("gem 'legion-llm', path: '../legion-llm'")
      expect(gemfile).to include("File.directory?(File.expand_path('../legion-llm', __dir__))")
    end

    it 'wires legion-tty for local development when present' do
      gemfile = File.read(File.expand_path('../../Gemfile', __dir__))

      expect(gemfile).to include("gem 'legion-tty', path: '../legion-tty'")
      expect(gemfile).to include("File.directory?(File.expand_path('../legion-tty', __dir__))")
    end

    it 'wires hosted lex-llm provider gems for local development' do
      gemfile = File.read(File.expand_path('../../Gemfile', __dir__))

      expect(gemfile).to include('azure-foundry')
      expect(gemfile).to include('bedrock')
      expect(gemfile).to include('vertex')
    end

    it 'wires lex-llm-ledger for local development when present' do
      gemfile = File.read(File.expand_path('../../Gemfile', __dir__))

      expect(gemfile).to include("gem 'lex-llm-ledger', path: '../extensions-ai/lex-llm-ledger'")
      expect(gemfile).to include("File.directory?(File.expand_path('../extensions-ai/lex-llm-ledger', __dir__))")
    end
  end

  describe '.require_identity_extensions' do
    let(:lex_identity) do
      {
        gem_name:      'lex-identity-system',
        category:      :identity,
        tier:          0,
        segments:      %w[identity system],
        const_path:    'Legion::Extensions::Identity::System',
        require_path:  'legion/extensions/identity/system',
        settings_path: %i[identity system]
      }
    end
    let(:lex_http) do
      {
        gem_name:      'lex-http',
        category:      :core,
        tier:          1,
        segments:      ['http'],
        const_path:    'Legion::Extensions::Http',
        require_path:  'legion/extensions/http',
        settings_path: [:http]
      }
    end

    before do
      allow(described_class).to receive(:find_extensions).and_return([lex_identity, lex_http])
      allow(described_class).to receive(:extension_settings_for_entry).and_return({})
      allow(described_class).to receive(:latest_installed_version)
      allow(described_class).to receive(:register_extension_handle)
      allow(described_class).to receive(:ensure_namespace)
      allow(described_class).to receive(:gem_load)
      allow(Legion::Extensions::Catalog).to receive(:register)
    end

    it 'requires identity extension files without loading non-identity extensions' do
      described_class.require_identity_extensions

      expect(described_class).to have_received(:gem_load).with(lex_identity)
      expect(described_class).not_to have_received(:gem_load).with(lex_http)
    end

    it 'does not require disabled identity extensions' do
      allow(described_class).to receive(:extension_settings_for_entry).with(lex_identity).and_return(enabled: false)
      allow(described_class).to receive(:extension_settings_for_entry).with(lex_http).and_return({})

      described_class.require_identity_extensions

      expect(described_class).not_to have_received(:gem_load)
    end
  end

  describe 'phase selection from installed names' do
    let(:names) { %w[lex-agentic-memory lex-identity-ldap lex-node lex-tick lex-unknown] }

    around do |example|
      previous = described_class.instance_variable_get(:@extensions)
      example.run
    ensure
      described_class.instance_variable_set(:@extensions, previous)
    end

    def phases_by_name
      entries = described_class.categorize_and_order(names)
      described_class.instance_variable_set(:@extensions, entries)
      described_class.send(:group_by_phase).to_h.transform_values { |rows| rows.map { |entry| entry[:gem_name] } }
    end

    it 'selects phase zero for identity providers before building any other extensions' do
      identity = described_class.categorize_and_order(names).find { |entry| entry[:gem_name] == 'lex-identity-ldap' }
      expect(identity).to include(category: :identity, tier: 0)
      expect(phases_by_name).to eq(0 => ['lex-identity-ldap'], 1 => %w[lex-node lex-tick lex-agentic-memory lex-unknown])
    end

    it 'uses partial phase overrides without losing the configured category type or agentic filter' do
      filters = { categories: { identity: { phase: 2 } }, agentic: { blocked: ['lex-agentic-*'] } }
      Legion::Settings.with_overlay(extensions: filters) do
        expect(phases_by_name).to eq(1 => %w[lex-node lex-tick lex-unknown], 2 => ['lex-identity-ldap'])
      end
      expect(phases_by_name[0]).to eq(['lex-identity-ldap'])
    end
  end
end
