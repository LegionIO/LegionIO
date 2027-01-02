# frozen_string_literal: true

require 'spec_helper'
require 'mcp'
require 'legion/settings/extensions'

RSpec.describe Legion::Tools::Discovery, 'published input schemas' do
  let(:runner) do
    Module.new do
      extend Legion::Extensions::Definitions

      def self.name = 'Legion::Extensions::SchemaExample::Runners::Checks'
      def self.send_message(from:, pattern: nil, payload: {}, hops: nil, **) = { success: true, from: from, pattern: pattern, payload: payload, hops: hops }
    end
  end

  let(:extension) do
    target = runner
    Module.new do
      def self.name = 'Legion::Extensions::SchemaExample'
      def self.mcp_tools? = true
      def self.mcp_tools_deferred? = false
      define_singleton_method(:runner_modules) { [target] }
    end
  end

  around do |example|
    previous = Legion::Settings::Extensions.instance_variable_get(:@tool_store)
    Legion::Settings::Extensions.instance_variable_set(:@tool_store, Legion::Settings::Extensions::Store.new)
    Legion::Tools::Registry.clear
    example.run
  ensure
    Legion::Tools::Registry.clear
    Legion::Settings::Extensions.instance_variable_set(:@tool_store, previous)
  end

  before do
    allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return([extension])
    allow(Legion::Extensions).to receive(:bundled_tool_modules).and_return({})
  end

  def published_schema(inputs: nil, options: {}, reflected: false, **)
    runner.definition(:send_message, inputs: inputs) if inputs
    functions = reflected ? {} : { send_message: { desc: 'Send', options: options } }
    allow(runner).to receive(:settings).and_return(functions: functions)
    if reflected
      allow(extension).to receive(:runners).and_return(
        checks: { runner_module: runner, class_methods: { send_message: { args: runner.method(:send_message).parameters } } }
      )
    end
    described_class.discover_and_register
    tool = Legion::Tools::Registry.all_tools.find { |item| item.tool_name.include?('schema_example') }
    expect(tool).not_to be_nil
    @published_tool = tool
    tool.input_schema
  end

  it 'publishes Mesh-style business pattern/type fields as properties and compiles them in the SDK' do
    inputs = { from: { type: :string, required: true }, pattern: { type: :symbol, required: false },
               type: { type: :symbol }, payload: { type: :hash }, hops: { type: :integer } }
    inputs.each_value(&:freeze)
    schema = published_schema(inputs: inputs.freeze)
    expect(schema).to include(type: 'object', required: ['from'])
    expect(schema).not_to have_key(:pattern)
    expect(schema.dig(:properties, 'pattern')).to eq(type: 'string')
    expect(schema.dig(:properties, 'payload')).to eq(type: 'object')
    compiled = ::MCP::Tool::InputSchema.new(schema)
    expect { compiled.validate_arguments('from' => 'peer', 'pattern' => 'local', 'type' => 'message', 'payload' => {}, 'hops' => 1) }
      .not_to raise_error
    expect { compiled.validate_arguments('payload' => {}) }.to raise_error(::MCP::Tool::InputSchema::ValidationError)
  end

  %i[inputs options].each do |source|
    it "preserves full JSON Schema #{source}, including genuine pattern constraints" do
      original = { 'type' => 'object', 'properties' => { 'code' => { 'type' => 'string', 'pattern' => '^ok$' } },
                   'required' => ['code'], 'additionalProperties' => false, 'pattern' => '^root-pattern$' }.freeze
      schema = source == :inputs ? published_schema(inputs: original) : published_schema(options: original)
      expect(schema).to eq(original)
      compiled = ::MCP::Tool::InputSchema.new(schema)
      expect { compiled.validate_arguments('code' => 'ok') }.not_to raise_error
      expect { compiled.validate_arguments('code' => 'wrong') }.to raise_error(::MCP::Tool::InputSchema::ValidationError)
    end
  end

  it 'preserves the existing Exec schema envelope without a root type' do
    schema = published_schema(inputs: { properties: { path: { type: 'string' } }, required: ['path'] })
    expect(schema).to include(type: 'object', properties: { path: { type: 'string' } }, required: ['path'])
    expect { ::MCP::Tool::InputSchema.new(schema).validate_arguments('path' => 'example') }.not_to raise_error
  end

  it 'reflects required keywords without inventing string types or splat business fields' do
    schema = published_schema(reflected: true)
    expect(schema).to include(required: ['from'])
    expect(schema[:properties].keys).to contain_exactly('from', 'pattern', 'payload', 'hops')
    expect(schema[:properties].values).to all(eq({}))
    expect { ::MCP::Tool::InputSchema.new(schema).validate_arguments('from' => 'peer', 'payload' => {}) }.not_to raise_error
  end

  it 'binds declared symbol strings at invocation without changing object values or extras' do
    published_schema(inputs: { from: { type: :string }, pattern: { type: :symbol }, payload: { type: :hash } })
    expect(runner).to receive(:send_message).with(from: 'peer', pattern: :broadcast, payload: { type: 'message' }, extra: 'unchanged').and_call_original
    @published_tool.call(from: 'peer', pattern: 'broadcast', payload: { type: 'message' }, extra: 'unchanged')
  end

  it 'leaves explicit string and ambiguous symbol-string input values as strings' do
    schema = published_schema(inputs: { from: { type: :string }, pattern: { type: %i[symbol string] } })
    expect { ::MCP::Tool::InputSchema.new(schema).validate_arguments('from' => 'peer', 'pattern' => 'broadcast') }.not_to raise_error
    expect(runner).to receive(:send_message).with(from: 'peer', pattern: 'broadcast').and_call_original
    @published_tool.call(from: 'peer', pattern: 'broadcast')
  end
end
