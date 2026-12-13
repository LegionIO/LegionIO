# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Tools::Discovery do
  before { Legion::Tools::Registry.clear }

  let(:mock_runner) do
    Module.new do
      def self.name
        'Legion::Extensions::TestExt::Runners::MyRunner'
      end

      def self.settings
        {
          functions: {
            do_thing: { desc: 'Does a thing', options: { properties: { id: { type: 'string' } } } }
          }
        }
      end

      def self.do_thing(**_params)
        { result: 'ok' }
      end
    end
  end

  let(:mock_extension) do
    mod = Module.new do
      def self.name
        'Legion::Extensions::TestExt'
      end

      def self.mcp_tools?
        true
      end

      def self.mcp_tools_deferred?
        false
      end
    end

    runner = mock_runner
    mod.define_singleton_method(:runner_modules) { [runner] }
    mod
  end

  describe '.discover_and_register' do
    before do
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([mock_extension])
    end

    it 'registers discovered tools into Registry' do
      described_class.discover_and_register
      expect(Legion::Tools::Registry.all_tools.size).to eq(1)
    end

    it 'builds correct tool_name' do
      described_class.discover_and_register
      tool = Legion::Tools::Registry.all_tools.first
      expect(tool.tool_name).to include('do_thing')
    end

    it 'sets deferred based on extension DSL' do
      described_class.discover_and_register
      tool = Legion::Tools::Registry.all_tools.first
      expect(tool.deferred?).to be false
    end

    it 'builds callable tool that delegates to runner' do
      described_class.discover_and_register
      tool = Legion::Tools::Registry.all_tools.first
      result = tool.call(id: '123')
      expect(result[:content].first[:text]).to include('ok')
    end
  end

  describe '.discover_and_register with mcp_tools? false' do
    let(:disabled_extension) do
      mod = Module.new do
        def self.name
          'Legion::Extensions::Disabled'
        end

        def self.mcp_tools?
          false
        end

        def self.mcp_tools_deferred?
          true
        end
      end
      runner = mock_runner
      mod.define_singleton_method(:runner_modules) { [runner] }
      mod
    end

    before do
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([disabled_extension])
    end

    it 'skips extensions with mcp_tools? false' do
      described_class.discover_and_register
      expect(Legion::Tools::Registry.all_tools).to be_empty
    end
  end

  describe 'trigger_words propagation' do
    before { Legion::Tools::Registry.clear }

    let(:runner_mod) do
      mod = Module.new do
        def self.name = 'Legion::Extensions::Testlex::Runners::Stuff'
        def self.mcp_tools? = true
        def self.mcp_tools_deferred? = true
        def self.trigger_words = %w[stuff things]
        def self.settings = { functions: { do_stuff: { desc: 'does stuff', options: {} } } }
        def self.do_stuff(**) = { result: true }
      end
      mod.extend(Legion::Extensions::Definitions)
      mod
    end

    let(:ext_mod) do
      runner = runner_mod
      Module.new do
        def self.name = 'Legion::Extensions::Testlex'
        def self.lex_name = 'testlex'
        def self.mcp_tools? = true
        def self.mcp_tools_deferred? = true
        def self.trigger_words = %w[test]
        define_singleton_method(:runner_modules) { [runner] }
      end
    end

    it 'propagates merged trigger words to registered tool classes' do
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([ext_mod])
      Legion::Tools::Discovery.discover_and_register

      tool = Legion::Tools::Registry.all_tools.first
      expect(tool.trigger_words).to include('stuff', 'things', 'test')
    end
  end

  describe 'scoped trigger provenance publication' do
    let(:provenance_runner) do
      runner = Module.new do
        def self.name
          'Legion::Extensions::Provenance::Runners::Records'
        end

        def self.settings
          { functions: { list_records: { desc: 'List records', options: {} } } }
        end

        def self.trigger_words
          %w[records runner-shared]
        end

        def self.list_records(id:)
          { result: id }
        end
      end
      runner.extend(Legion::Extensions::Definitions)
      runner.definition(:list_records, trigger_words: %w[list function-shared])
      runner
    end

    let(:provenance_extension) do
      runner = provenance_runner
      extension = Module.new do
        def self.name
          'Legion::Extensions::Provenance'
        end

        def self.lex_name
          'provenance'
        end

        def self.mcp_tools?
          true
        end

        def self.mcp_tools_deferred?
          true
        end

        def self.trigger_words
          %w[provenance extension-shared]
        end

        def self.sticky_tools?
          false
        end
      end
      extension.define_singleton_method(:runner_modules) { [runner] }
      extension
    end

    before do
      Legion::Tools::Registry.clear
      Legion::Settings::Extensions.reset!
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([provenance_extension])
    end

    after do
      Legion::Tools::Registry.clear
      Legion::Settings::Extensions.reset!
    end

    it 'publishes extension runner and function trigger sources through the real registry' do
      described_class.discover_and_register

      tool = Legion::Tools::Registry.all_tools.fetch(0)
      entry = Legion::Settings::Extensions.find_tool(tool.tool_name)

      expect(tool.trigger_sources).to eq(
        extension: %w[provenance extension-shared],
        runner:    %w[records runner-shared],
        function:  %w[list function-shared],
        declared:  []
      )
      expect(entry).to include(
        function:        'list_records',
        trigger_sources: tool.trigger_sources,
        trigger_words:   tool.trigger_words,
        deferred:        true,
        sticky:          false
      )
      expect(tool.trigger_words).to eq(
        %w[provenance extension-shared records runner-shared list function-shared]
      )
    end

    it 'reads function triggers from definition_for when settings functions are synthesized' do
      runner = provenance_runner
      allow(runner).to receive(:settings).and_return({ functions: {} })
      extension = provenance_extension
      extension.define_singleton_method(:runners) do
        {
          records: {
            runner_module: runner,
            class_methods: { list_records: { args: runner.method(:list_records).parameters } }
          }
        }
      end
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([extension])

      described_class.discover_and_register

      tool = Legion::Tools::Registry.all_tools.fetch(0)
      expect(tool.trigger_sources[:function]).to eq(%w[list function-shared])
      expect(Legion::Settings::Extensions.find_tool(tool.tool_name)[:function]).to eq('list_records')
    end

    it 'keeps function triggers distinct from inherited scope and ignores meta trigger_words' do
      runner = provenance_runner
      allow(runner).to receive(:settings).and_return(
        functions: { list_records: { desc: 'List records', options: {}, trigger_words: ['not-a-source'] } }
      )
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([provenance_extension])

      described_class.discover_and_register

      tool = Legion::Tools::Registry.all_tools.fetch(0)
      expect(tool.trigger_sources).to eq(
        extension: %w[provenance extension-shared],
        runner:    %w[records runner-shared],
        function:  %w[list function-shared],
        declared:  []
      )
      expect(tool.trigger_words).not_to include('not-a-source')
      expect(tool.trigger_words.count('function-shared')).to eq(1)
    end

    it 'keeps default extension and runner triggers when no function declaration exists' do
      runner = Module.new do
        def self.name = 'Legion::Extensions::Provenance::Runners::Defaulted'
        def self.settings = { functions: { list_records: { options: {} } } }
        def self.list_records(**) = { result: 'ok' }
      end
      extension = Module.new do
        def self.name = 'Legion::Extensions::Provenance'
        def self.lex_name = 'provenance'
        def self.mcp_tools? = true
        def self.trigger_words = ['extension']
      end
      extension.define_singleton_method(:runner_modules) { [runner] }
      extension.define_singleton_method(:runners) do
        {
          defaulted: {
            runner_module: runner,
            trigger_words: ['default-runner'],
            class_methods: {}
          }
        }
      end
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([extension])

      described_class.discover_and_register

      tool = Legion::Tools::Registry.all_tools.fetch(0)
      expect(tool.trigger_sources).to eq(
        extension: ['extension'],
        runner:    ['default-runner'],
        function:  [],
        declared:  []
      )
    end

    it 'rebuilds complete provenance and removes deleted terms on rediscovery' do
      described_class.discover_and_register
      first_name = Legion::Tools::Registry.all_tools.fetch(0).tool_name
      expect(Legion::Settings::Extensions.find_tool(first_name)[:trigger_words]).to include('function-shared')

      provenance_runner.definition(:list_records, trigger_words: ['replacement'])
      Legion::Tools::Registry.clear
      described_class.discover_and_register

      entry = Legion::Settings::Extensions.find_tool(first_name)
      expect(entry[:trigger_sources][:function]).to eq(['replacement'])
      expect(entry[:trigger_words]).not_to include('function-shared')
    end

    it 'preserves callable schema and deferred/sticky flags while publishing provenance' do
      described_class.discover_and_register

      tool = Legion::Tools::Registry.all_tools.fetch(0)
      entry = Legion::Settings::Extensions.find_tool(tool.tool_name)

      expect(tool.input_schema).to eq(type: 'object', properties: {})
      expect(entry[:input_schema]).to eq(tool.input_schema)
      expect(tool.deferred?).to be true
      expect(tool.sticky).to be false
      expect(tool.call(id: 7)[:content].first[:text]).to include('7')
    end

    it 'publishes distinct function evidence for sibling functions on one runner' do
      runner = Module.new do
        def self.name = 'Legion::Extensions::Provenance::Runners::Records'

        def self.settings
          { functions: { status: { options: {} }, push: { options: {} } } }
        end

        def self.status(**) = { status: true }
        def self.push(**) = { pushed: true }
      end
      runner.extend(Legion::Extensions::Definitions)
      runner.definition(:status, trigger_words: %w[status working-tree])
      runner.definition(:push, trigger_words: %w[push upstream])
      extension = provenance_extension
      extension.define_singleton_method(:runner_modules) { [runner] }
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([extension])

      described_class.discover_and_register

      entries = Legion::Settings::Extensions.tools.sort_by { |entry| entry[:function] }
      expect(entries.map { |entry| entry[:function] }).to eq(%w[push status])
      expect(entries.find { |entry| entry[:function] == 'push' }[:trigger_sources][:function]).to eq(%w[push upstream])
      expect(entries.find { |entry| entry[:function] == 'status' }[:trigger_sources][:function]).to eq(%w[status working-tree])
    end

    it 'publishes generated metadata with empty declared provenance and a legacy projection' do
      described_class.discover_and_register

      tool = Legion::Tools::Registry.all_tools.fetch(0)
      entry = Legion::Settings::Extensions.find_tool(tool.tool_name)
      expect(tool.trigger_sources[:declared]).to eq([])
      expect(entry[:trigger_sources][:declared]).to eq([])
      expect(entry[:trigger_words]).to eq(tool.trigger_words)
      expect(entry.slice(:extension, :runner, :function)).to eq(
        extension: 'lex-provenance',
        runner:    'records',
        function:  'list_records'
      )
    end
  end

  describe 'synthesized input schemas' do
    it 'marks required positional and keyword arguments without asserting unknown types' do
      schema = described_class.send(
        :build_schema_from_args,
        [%i[req positional], %i[opt optional], %i[keyreq query], %i[key limit],
         %i[rest args], %i[keyrest kwargs], %i[block block]]
      )

      expect(schema).to eq(
        properties: {
          'positional' => {},
          'optional'   => {},
          'query'      => {},
          'limit'      => {}
        },
        required:   %w[positional query]
      )
    end

    it 'prefers an explicit definition schema over synthesized metadata' do
      defn = { inputs: { type: 'object', properties: { limit: { type: 'integer' } }, required: ['limit'] } }
      extension = Module.new do
        def self.name = 'Legion::Extensions::Schema'
        def self.trigger_words = []
      end
      runner = Module.new do
        def self.name = 'Legion::Extensions::Schema::Runners::Typed'
        def self.trigger_words = []
      end
      attrs = described_class.send(
        :tool_attributes,
        extension,
        runner,
        :query,
        { desc: 'Query', options: { properties: { limit: { type: 'string' } } } },
        defn,
        false
      )

      expect(attrs[:input_schema]).to eq(defn[:inputs])
    end

    it 'does not infer types from argument names or evaluate defaults' do
      schema = described_class.send(
        :build_schema_from_args,
        [%i[key limit], %i[key min_confidence], %i[key skip], %i[key tags]]
      )

      expect(schema[:properties]).to eq(
        'limit'          => {},
        'min_confidence' => {},
        'skip'           => {},
        'tags'           => {}
      )
    end
  end

  describe 'sticky attribute on discovered tool classes' do
    let(:ext) do
      mod = Module.new
      mod.extend(Legion::Extensions::Core) if Legion::Extensions.const_defined?(:Core, false)
      mod
    end

    it 'sets sticky true when extension returns true from sticky_tools?' do
      allow(ext).to receive(:sticky_tools?).and_return(true)
      attrs = Legion::Tools::Discovery.send(:tool_attributes, ext, double(name: 'Ext::Runners::Test'),
                                            :do_thing, { desc: 'test', options: {} }, nil, false)
      expect(attrs[:sticky]).to eq(true)
    end

    it 'sets sticky false when extension returns false' do
      allow(ext).to receive(:sticky_tools?).and_return(false)
      attrs = Legion::Tools::Discovery.send(:tool_attributes, ext, double(name: 'Ext::Runners::Test'),
                                            :do_thing, { desc: 'test', options: {} }, nil, false)
      expect(attrs[:sticky]).to eq(false)
    end

    it 'treats nil return from sticky_tools? as false (conservative opt-out)' do
      allow(ext).to receive(:sticky_tools?).and_return(nil)
      attrs = Legion::Tools::Discovery.send(:tool_attributes, ext, double(name: 'Ext::Runners::Test'),
                                            :do_thing, { desc: 'test', options: {} }, nil, false)
      expect(attrs[:sticky]).to eq(false)
    end

    it 'calls sticky() on the created tool class' do
      allow(ext).to receive(:sticky_tools?).and_return(false)
      tool_class = Legion::Tools::Discovery.send(:build_tool_class,
                                                 ext:        ext,
                                                 runner_mod: double(name: 'Ext::Runners::Test', respond_to?: false),
                                                 func_name:  :do_thing,
                                                 meta:       { desc: 'test', options: {} },
                                                 defn:       nil,
                                                 deferred:   false)
      expect(tool_class.sticky).to eq(false)
    end
  end

  describe 'runner-level override' do
    let(:override_runner) do
      Module.new do
        def self.name
          'Legion::Extensions::Override::Runners::Special'
        end

        def self.mcp_tools?
          false
        end

        def self.settings
          {
            functions: {
              hidden: { desc: 'Hidden', options: {} }
            }
          }
        end
      end
    end

    let(:override_extension) do
      mod = Module.new do
        def self.name
          'Legion::Extensions::Override'
        end

        def self.mcp_tools?
          true
        end

        def self.mcp_tools_deferred?
          true
        end
      end
      runner = override_runner
      mod.define_singleton_method(:runner_modules) { [runner] }
      mod
    end

    before do
      allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([override_extension])
    end

    it 'respects runner-level mcp_tools? override' do
      described_class.discover_and_register
      expect(Legion::Tools::Registry.all_tools).to be_empty
    end
  end
end
