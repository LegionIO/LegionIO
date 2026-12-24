# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

RSpec.describe Legion::Extensions do
  describe '.find_extensions' do
    let(:mock_specs) do
      [
        { name: 'lex-node', version: '0.1.0' },
        { name: 'lex-agentic-cognitive-anchor', version: '0.1.0' },
        { name: 'lex-claude', version: '0.1.0' },
        { name: 'lex-consul', version: '0.1.0' }
      ]
    end

    before do
      described_class.instance_variable_set(:@extensions, nil)
      allow(described_class).to receive(:gem_names_for_discovery).and_return(mock_specs)
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(
        core: %w[lex-node], ai: %w[lex-claude], gaia: [],
        categories: {
          core:    { type: :list, tier: 1 },
          ai:      { type: :list, tier: 2 },
          gaia:    { type: :list, tier: 3 },
          agentic: { type: :prefix, tier: 4 }
        },
        blocked: [], agentic: { allowed: nil, blocked: [] }
      )
      allow(Legion::Settings).to receive(:[]).with(:role).and_return({ profile: nil })
    end

    it 'returns an array of entry hashes' do
      result = described_class.find_extensions
      expect(result).to be_an(Array)
      expect(result).not_to be_empty
    end

    it 'keeps temporary defaults out of discovery while settings are being replaced' do
      allow(Legion::Readiness).to receive(:status).and_return({ settings: false })
      expect(described_class).not_to receive(:gem_names_for_discovery)
      expect(described_class.find_extensions).to be_empty
      expect(described_class.instance_variable_get(:@extensions)).to be_nil
    end

    it 'discards a discovery that crossed a settings replacement before publishing it' do
      allow(Legion::Settings).to receive(:get).and_return(Object.new, Object.new)
      expect(described_class.find_extensions).to be_empty
      expect(described_class.instance_variable_get(:@extensions)).to be_nil
      expect(described_class.find_extensions).not_to be_empty
    end

    it 'each entry has required keys' do
      result = described_class.find_extensions
      entry = result.first
      expect(entry).to include(:gem_name, :category, :tier, :segments, :const_path, :require_path)
    end

    it 'returns extensions in tier order (core before ai before agentic before default)' do
      result = described_class.find_extensions
      names = result.map { |e| e[:gem_name] }
      expect(names.index('lex-node')).to be < names.index('lex-claude')
      expect(names.index('lex-claude')).to be < names.index('lex-agentic-cognitive-anchor')
      expect(names.index('lex-agentic-cognitive-anchor')).to be < names.index('lex-consul')
    end

    it 'only includes lex-* gems, excluding non-lex gems' do
      allow(described_class).to receive(:gem_names_for_discovery).and_return(
        [{ name: 'not-a-lex', version: '1.0.0' }, { name: 'lex-real', version: '0.2.0' }]
      )
      result = described_class.find_extensions
      gem_names = result.map { |e| e[:gem_name] }
      expect(gem_names).not_to include('not-a-lex')
      expect(gem_names).to include('lex-real')
    end

    it 'includes lex-node entry' do
      result = described_class.find_extensions
      gem_names = result.map { |e| e[:gem_name] }
      expect(gem_names).to include('lex-node')
    end

    it 'includes lex-agentic-cognitive-anchor entry' do
      result = described_class.find_extensions
      gem_names = result.map { |e| e[:gem_name] }
      expect(gem_names).to include('lex-agentic-cognitive-anchor')
    end

    context 'when running under Bundler' do
      it 'uses Bundler.load.specs for discovery' do
        fake_spec = double('spec', name: 'lex-fake', version: '0.1.0')
        fake_bundler_load = double('bundler_load', specs: [fake_spec])
        allow(described_class).to receive(:gem_names_for_discovery).and_call_original
        allow(Bundler).to receive(:load).and_return(fake_bundler_load)

        described_class.instance_variable_set(:@extensions, nil)
        described_class.find_extensions

        extensions = described_class.instance_variable_get(:@extensions)
        gem_names = extensions.map { |e| e[:gem_name] }
        expect(gem_names).to include('lex-fake')
      end
    end

    context 'when Bundler is not defined' do
      it 'falls back to Gem::Specification.latest_specs' do
        hide_const('Bundler')
        fake_spec = double('spec', name: 'lex-fallback', version: double(to_s: '0.1.0'))
        allow(Gem::Specification).to receive(:latest_specs).and_return([fake_spec])
        allow(described_class).to receive(:gem_names_for_discovery).and_call_original

        described_class.instance_variable_set(:@extensions, nil)
        described_class.find_extensions

        extensions = described_class.instance_variable_get(:@extensions)
        gem_names = extensions.map { |e| e[:gem_name] }
        expect(gem_names).to include('lex-fallback')
      end
    end
  end

  describe '.autobuild_submodules' do
    let(:parent) { stub_const('Legion::Extensions::Example', Module.new { extend Legion::Extensions::Core }) }
    let(:config) { Legion::Settings::Loader.new[:extensions] }
    let(:role) { {} }
    let(:gems) { %w[lex-example lex-example-ledger lex-example-azure lex-example-provider] }

    around do |example|
      previous = %i[@extensions @packaged_extension_paths @pending_actors].to_h do |key|
        [key, described_class.instance_variable_get(key)]
      end
      described_class.instance_variable_set(:@extensions, nil)
      described_class.instance_variable_set(:@pending_actors, [])
      example.run
    ensure
      previous.each { |key, value| described_class.instance_variable_set(key, value) }
    end

    before do
      allow(described_class).to receive(:gem_names_for_discovery).and_return(gems.map { |name| { name: name } })
      allow(parent).to receive(:extension_path).and_return('/lex-example/lib/legion/extensions/example')
    end

    def scan_parent
      Legion::Settings.with_overlay(extensions: config, role: role) do
        entries = described_class.find_extensions
        described_class.send(:autobuild_submodules, parent, false)
        entries.map { |entry| entry[:gem_name] }
      end
    end

    it 'publishes only filtered entries and keeps a late reader from replacing the next role' do
      role.merge!(profile: :custom, extensions: ['example'])
      paused = Queue.new
      resume = Queue.new
      reader = Thread.current
      allow(described_class).to receive(:apply_role_filter).and_wrap_original do |method, **options|
        unless Thread.current == reader
          paused << true
          resume.pop(timeout: 5)
        end
        method.call(**options)
      end
      settings = { extensions: config, role: role.dup }
      worker = Thread.new { Legion::Settings.with_overlay(settings) { described_class.find_extensions } }
      expect(paused.pop(timeout: 2)).to be(true)
      expect(scan_parent).to eq(['lex-example'])
      role[:extensions] = %w[example example-provider]
      Legion::Settings.with_overlay(extensions: config, role: role) { described_class.require_identity_extensions }
      resume << true
      expect(worker.join(2)).not_to be_nil
      expect(worker.value).to equal(described_class.find_extensions)
      expect(scan_parent).to contain_exactly('lex-example', 'lex-example-provider')
    ensure
      resume << true
      worker&.join(3)
    end

    it 'refreshes a preview after settings load without losing ownership of filtered packages' do
      child = stub_const("#{parent.name}::Ledger", Module.new { extend Legion::Extensions::Core })
      allow(child).to receive(:autobuild)
      expect(scan_parent).to match_array(gems)
      role.merge!(profile: :custom, extensions: %w[example example-ledger])
      config[:blocked] = ['lex-example-ledger']
      Legion::Settings.with_overlay(extensions: config, role: role) { described_class.require_identity_extensions }
      expect(scan_parent).to eq(['lex-example'])

      config[:blocked] = ['lex-example-provider']
      role.replace(profile: :cognitive)
      Legion::Settings.with_overlay(extensions: config, role: role) { described_class.require_identity_extensions }
      expect(scan_parent).to contain_exactly('lex-example', 'lex-example-ledger', 'lex-example-azure')
      expect(child).not_to have_received(:autobuild)
    end

    it 'leaves version-only namespaces for their own phase, even when the gem contains runner files' do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, 'lib/legion/extensions/example/ledger/runners'))
        allow(Gem::Specification).to receive(:find_by_name).and_call_original
        allow(Gem::Specification).to receive(:find_by_name).with('lex-example-ledger').and_return(double(gem_dir: dir))
        ledger = stub_const("#{parent.name}::Ledger", Module.new)
        stub_const("#{ledger.name}::VERSION", '1.0.0')
        expect(scan_parent).to include('lex-example-ledger')
        expect(ledger).not_to respond_to(:autobuild)
        expect(ledger.constants(false)).to eq([:VERSION])
      end
    end

    it 'skips already extended packages, aliases and autoloads before evaluating the packaged constant' do
      child = stub_const("#{parent.name}::Provider", Module.new { extend Legion::Extensions::Core })
      allow(child).to receive(:autobuild)
      stub_const("#{parent.name}::AliasProvider", child)
      parent.autoload(:Azure, 'legion/extensions/example/azure')
      scan_parent
      expect(parent.autoload?(:Azure)).to eq('legion/extensions/example/azure')
      expect(child).not_to have_received(:autobuild)
    end

    it 'keeps blocked, disabled and role-filtered packages out of the parent build' do
      config[:blocked] = ['lex-example-ledger']
      config[:example] = { provider: { enabled: false } }
      role.merge!(profile: :custom, extensions: %w[example example-ledger example-provider])
      children = %w[Ledger Azure Provider].map do |name|
        child = stub_const("#{parent.name}::#{name}", Module.new { extend Legion::Extensions::Core })
        allow(child).to receive(:autobuild)
        child
      end
      expect(scan_parent).to contain_exactly('lex-example', 'lex-example-provider')
      children.each { |child| expect(child).not_to have_received(:autobuild) }
    end

    it 'still injects Core into a bundled directory and only builds the canonical child once' do
      Dir.mktmpdir do |dir|
        allow(parent).to receive(:extension_path).and_return(dir)
        FileUtils.mkdir_p(File.join(dir, 'worker/runners'))
        worker = stub_const("#{parent.name}::Worker", Module.new)
        stub_const("#{parent.name}::OtherWorker", worker)
        allow(described_class).to receive(:autobuild_one_submodule)
        scan_parent
        expect(worker).to be_a(Legion::Extensions::Core)
        expect(described_class).to have_received(:autobuild_one_submodule).with(parent, worker, :Worker, false).once
      end
    end

    it 'distinguishes a shared actor base class from an extension actor namespace' do
      helper = stub_const("#{parent.name}::Discovery", Module.new)
      stub_const("#{helper.name}::Actor", Class.new(Legion::Extensions::Actors::Every))
      scan_parent
      expect(helper).not_to respond_to(:autobuild)
    end

    it 'propagates a broken bundled builder to the extension loader' do
      child = stub_const("#{parent.name}::Worker", Module.new { extend Legion::Extensions::Core })
      allow(child).to receive(:autobuild).and_raise(NoMethodError, 'missing builder method')
      expect { scan_parent }.to raise_error(NoMethodError, 'missing builder method')
    end
  end

  describe '.ensure_namespace' do
    it 'creates intermediate modules for nested const path' do
      described_class.ensure_namespace('Legion::Extensions::Agentic::Cognitive::TestEnsure')
      expect(Legion::Extensions::Agentic).to be_a(Module)
      expect(Legion::Extensions::Agentic::Cognitive).to be_a(Module)
    end

    it 'does NOT create the final constant (TestEnsure itself)' do
      described_class.ensure_namespace('Legion::Extensions::Agentic::Cognitive::TestEnsureLeaf')
      expect(Legion::Extensions::Agentic::Cognitive.const_defined?(:TestEnsureLeaf, false)).to be false
    end

    it 'is idempotent — calling twice does not raise' do
      expect do
        described_class.ensure_namespace('Legion::Extensions::Agentic::Cognitive::TestEnsure')
        described_class.ensure_namespace('Legion::Extensions::Agentic::Cognitive::TestEnsure')
      end.not_to raise_error
    end

    it 'does nothing for flat extensions (no intermediate modules needed)' do
      expect { described_class.ensure_namespace('Legion::Extensions::Node') }.not_to raise_error
    end

    it 'does nothing for two-segment paths (Legion::Extensions::X has no intermediates)' do
      expect { described_class.ensure_namespace('Legion::Extensions::SomeThing') }.not_to raise_error
    end
  end

  describe '.categorize_and_order' do
    let(:gem_names) do
      %w[
        lex-consul lex-node lex-agentic-cognitive-anchor lex-claude
        lex-tick lex-tasker lex-agentic-attention-spotlight lex-slack
        lex-openai lex-apollo
      ]
    end

    let(:ext_settings) do
      {
        core:       %w[lex-node lex-tasker],
        ai:         %w[lex-claude lex-openai],
        gaia:       %w[lex-tick lex-apollo],
        categories: {
          core:    { type: :list, tier: 1 },
          ai:      { type: :list, tier: 2 },
          gaia:    { type: :list, tier: 3 },
          agentic: { type: :prefix, tier: 4 }
        },
        blocked:    ['lex-slack'],
        agentic:    { allowed: nil, blocked: [] }
      }
    end

    before do
      allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(ext_settings)
    end

    it 'returns gems in tier order' do
      result = described_class.categorize_and_order(gem_names)
      names = result.map { |r| r[:gem_name] }
      expect(names.index('lex-node')).to be < names.index('lex-claude')
      expect(names.index('lex-claude')).to be < names.index('lex-tick')
      expect(names.index('lex-tick')).to be < names.index('lex-agentic-cognitive-anchor')
      expect(names.index('lex-agentic-cognitive-anchor')).to be < names.index('lex-consul')
    end

    it 'excludes blocked gems' do
      result = described_class.categorize_and_order(gem_names)
      expect(result.map { |r| r[:gem_name] }).not_to include('lex-slack')
    end

    it 'schedules each gem once at the first matching tier' do
      ext_settings[:core] += %w[lex-node lex-claude]
      result = described_class.categorize_and_order(gem_names + ['lex-consul'])
      expect(result.map { |entry| entry[:gem_name] }).to match_array(gem_names - ['lex-slack'])
      expect(result.find { |entry| entry[:gem_name] == 'lex-claude' }[:category]).to eq(:core)
    end

    it 'keeps excluded agentic gems out of the list and default categories' do
      ext_settings[:agentic] = { allowed: ['lex-agentic-attention-*'], blocked: ['lex-agentic-attention-spotlight'] }
      ext_settings[:gaia] << 'lex-agentic-attention-spotlight'
      result = described_class.categorize_and_order(gem_names + ['lex-agentic-attention-blink'])
      expect(result.map { |entry| entry[:gem_name] }.grep(/^lex-agentic-/)).to eq(['lex-agentic-attention-blink'])
    end

    it 'skips list gems that are not in the input' do
      result = described_class.categorize_and_order(['lex-node'])
      names = result.map { |r| r[:gem_name] }
      expect(names).to eq(['lex-node'])
    end

    it 'assigns correct categories' do
      result = described_class.categorize_and_order(gem_names)
      by_name = result.to_h { |r| [r[:gem_name], r] }
      expect(by_name['lex-node'][:category]).to eq(:core)
      expect(by_name['lex-claude'][:category]).to eq(:ai)
      expect(by_name['lex-tick'][:category]).to eq(:gaia)
      expect(by_name['lex-agentic-cognitive-anchor'][:category]).to eq(:agentic)
      expect(by_name['lex-consul'][:category]).to eq(:default)
    end

    it 'derives nested const_path for agentic gems' do
      result = described_class.categorize_and_order(gem_names)
      anchor = result.find { |r| r[:gem_name] == 'lex-agentic-cognitive-anchor' }
      expect(anchor[:const_path]).to eq('Legion::Extensions::Agentic::Cognitive::Anchor')
    end

    it 'derives flat const_path for list-category gems' do
      result = described_class.categorize_and_order(gem_names)
      node = result.find { |r| r[:gem_name] == 'lex-node' }
      expect(node[:const_path]).to eq('Legion::Extensions::Node')
    end

    it 'derives flat const_path for default-tier gems' do
      result = described_class.categorize_and_order(gem_names)
      consul = result.find { |r| r[:gem_name] == 'lex-consul' }
      expect(consul[:const_path]).to eq('Legion::Extensions::Consul')
    end

    it 'each entry includes gem_name, category, tier, segments, const_path, require_path' do
      result = described_class.categorize_and_order(['lex-node'])
      entry = result.first
      expect(entry).to include(:gem_name, :category, :tier, :segments, :const_path, :require_path)
    end

    it 'derives a nested settings path for hyphenated nested extensions' do
      entry = described_class.build_extension_entry('lex-foo-bar', :default, {}, nesting: false)
      expect(entry[:const_path]).to eq('Legion::Extensions::Foo::Bar')
      expect(entry[:settings_path]).to eq(%i[foo bar])
    end

    it 'derives a flat settings path for underscored flat extensions' do
      entry = described_class.build_extension_entry('lex-foo_bar', :default, {}, nesting: false)
      expect(entry[:const_path]).to eq('Legion::Extensions::FooBar')
      expect(entry[:settings_path]).to eq([:foo_bar])
    end
  end

  describe '.check_reserved_words' do
    it 'warns when an unknown-origin gem uses a reserved category prefix' do
      expect(Legion::Logging).to receive(:warn).with(/reserved prefix/)
      described_class.check_reserved_words('lex-agentic-custom-thing', known_org: false)
    end

    it 'does not warn for known org gems' do
      expect(Legion::Logging).not_to receive(:warn)
      described_class.check_reserved_words('lex-agentic-cognitive-anchor', known_org: true)
    end

    it 'warns when first segment is a reserved word' do
      expect(Legion::Logging).to receive(:warn).with(/reserved word/)
      described_class.check_reserved_words('lex-transport-adapter', known_org: false)
    end

    it 'does not raise, just warns' do
      expect { described_class.check_reserved_words('lex-transport-adapter', known_org: false) }.not_to raise_error
    end
  end

  describe '.apply_role_filter' do
    # @extensions is now an array of entry hashes, each with :gem_name
    def build_entry(gem_name, category, tier)
      segments = gem_name.delete_prefix('lex-').split('-')
      {
        gem_name:     gem_name,
        category:     category,
        tier:         tier,
        segments:     segments,
        const_path:   "Legion::Extensions::#{segments.map(&:capitalize).join('::')}",
        require_path: "legion/extensions/#{segments.join('/')}"
      }
    end

    let(:sample_entries) do
      [
        build_entry('lex-node',      :core,    1),
        build_entry('lex-tasker',    :core,    1),
        build_entry('lex-health',    :core,    1),
        build_entry('lex-attention', :default, 5),
        build_entry('lex-memory',    :default, 5),
        build_entry('lex-claude',    :ai,      2),
        build_entry('lex-llm',       :ai,      2),
        build_entry('lex-llm-openai', :ai,     2),
        build_entry('lex-github',    :default, 5),
        build_entry('lex-slack',     :default, 5)
      ]
    end

    before do
      described_class.instance_variable_set(:@extensions, sample_entries.dup)
      allow(Legion::Settings).to receive(:[]).and_call_original
    end

    def ext_gem_names
      described_class.instance_variable_get(:@extensions).map { |e| e[:gem_name] }
    end

    context 'when profile is nil' do
      it 'loads all extensions' do
        allow(Legion::Settings).to receive(:[]).with(:role).and_return({ profile: nil })
        described_class.send(:apply_role_filter)
        expect(described_class.instance_variable_get(:@extensions).count).to eq(10)
      end
    end

    context 'when profile is :core' do
      it 'only loads core extensions' do
        allow(Legion::Settings).to receive(:[]).with(:role).and_return({ profile: 'core' })
        described_class.send(:apply_role_filter)
        names = ext_gem_names
        expect(names).to include('lex-node', 'lex-tasker', 'lex-health')
        expect(names).not_to include('lex-attention', 'lex-slack')
      end
    end

    context 'when profile is :cognitive' do
      it 'loads core + agentic extensions without legacy or native LLM providers' do
        allow(Legion::Settings).to receive(:[]).with(:role).and_return({ profile: 'cognitive' })
        described_class.send(:apply_role_filter)
        names = ext_gem_names
        expect(names).to include('lex-node', 'lex-memory')
        expect(names).not_to include('lex-claude', 'lex-llm', 'lex-llm-openai')
      end
    end

    context 'when profile is :custom' do
      it 'only loads listed extensions' do
        allow(Legion::Settings).to receive(:[]).with(:role).and_return({
                                                                         profile:    'custom',
                                                                         extensions: %w[node github]
                                                                       })
        described_class.send(:apply_role_filter)
        expect(ext_gem_names).to match_array(%w[lex-node lex-github])
      end
    end

    context 'when profile is :dev' do
      it 'loads core + ai + essential agentic' do
        allow(Legion::Settings).to receive(:[]).with(:role).and_return({ profile: 'dev' })
        described_class.send(:apply_role_filter)
        names = ext_gem_names
        expect(names).to include('lex-node', 'lex-memory', 'lex-llm', 'lex-llm-openai')
        expect(names).not_to include('lex-claude', 'lex-slack', 'lex-github')
      end
    end

    context 'when profile is unknown' do
      it 'loads all extensions' do
        allow(Legion::Settings).to receive(:[]).with(:role).and_return({ profile: 'unknown_thing' })
        described_class.send(:apply_role_filter)
        expect(described_class.instance_variable_get(:@extensions).count).to eq(10)
      end
    end
  end
end
