# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Tools::Base do
  let(:tool_class) do
    Class.new(described_class) do
      tool_name 'test.example'
      description 'A test tool'
      input_schema(
        properties: {
          name: { type: 'string', description: 'Name' }
        },
        required:   ['name']
      )

      class << self
        def call(name:)
          text_response({ greeting: "hello #{name}" })
        end
      end
    end
  end

  let(:deferred_tool) do
    Class.new(described_class) do
      tool_name 'test.deferred'
      description 'A deferred tool'
      deferred true
    end
  end

  describe 'DSL' do
    it 'stores tool_name' do
      expect(tool_class.tool_name).to eq('test.example')
    end

    it 'stores description' do
      expect(tool_class.description).to eq('A test tool')
    end

    it 'stores input_schema' do
      expect(tool_class.input_schema).to include(:properties)
    end

    it 'defaults deferred to false' do
      expect(tool_class.deferred?).to be false
    end

    it 'allows deferred override' do
      expect(deferred_tool.deferred?).to be true
    end
  end

  describe '.text_response' do
    it 'wraps data in content array' do
      result = tool_class.text_response({ key: 'val' })
      expect(result[:content]).to be_an(Array)
      expect(result[:content].first[:type]).to eq('text')
    end

    it 'passes strings through directly' do
      result = tool_class.text_response('raw text')
      expect(result[:content].first[:text]).to eq('raw text')
    end
  end

  describe '.error_response' do
    it 'wraps error with error flag' do
      result = tool_class.error_response('broke')
      expect(result[:error]).to be true
    end
  end

  describe '.trigger_words' do
    let(:tool_class) { Class.new(described_class) }

    it 'defaults to an empty array' do
      expect(tool_class.trigger_words).to eq([])
    end

    it 'stores and returns trigger words' do
      tool_class.trigger_words(%w[git github gh])
      expect(tool_class.trigger_words).to eq(%w[git github gh])
    end
  end

  describe '.trigger_sources' do
    let(:tool_class) { Class.new(described_class) }

    it 'retains trigger_words as the derived declared-source projection' do
      expect(tool_class.trigger_sources).to eq(extension: [], runner: [], function: [], declared: [])

      tool_class.trigger_words(%w[manual shared])

      expect(tool_class.trigger_sources).to eq(
        extension: [],
        runner:    [],
        function:  [],
        declared:  %w[manual shared]
      )
      expect(tool_class.trigger_words).to eq(%w[manual shared])
    end

    it 'derives effective words from scoped sources without a second writable list' do
      sources = {
        extension: %w[extension shared],
        runner:    %w[runner shared],
        function:  ['function phrase'],
        declared:  []
      }
      tool_class.trigger_sources(value: sources)

      expect(tool_class.trigger_sources).to eq(sources)
      expect(tool_class.trigger_words).to eq(['extension', 'shared', 'runner', 'function phrase'])

      sources[:extension] << 'mutated'
      expect(tool_class.trigger_sources[:extension]).to eq(%w[extension shared])

      tool_class.trigger_words(%w[manual shared])
      expect(tool_class.trigger_words).to eq(['extension', 'shared', 'runner', 'function phrase', 'manual'])
      expect(tool_class.trigger_sources[:declared]).to eq(%w[manual shared])
    end

    it 'rejects malformed or contradictory scoped metadata through the shared normalizer' do
      expect do
        tool_class.trigger_sources(value: { unknown: ['term'] })
      end.to raise_error(ArgumentError, /unknown trigger_sources bucket/)

      expect do
        tool_class.trigger_sources(value: {
                                     extension: ['term'],
                                     runner:    [],
                                     function:  [],
                                     declared:  []
                                   })
      end.not_to raise_error
    end
  end

  describe '.sticky' do
    let(:tool_class) { Class.new(described_class) }

    it 'defaults to true when never set' do
      expect(tool_class.sticky).to eq(true)
    end

    it 'returns false when set to false' do
      tool_class.sticky(false)
      expect(tool_class.sticky).to eq(false)
    end

    it 'returns true when set to true' do
      tool_class.sticky(true)
      expect(tool_class.sticky).to eq(true)
    end

    it 'is a no-op read when called with nil' do
      tool_class.sticky(false)
      tool_class.sticky(nil) # should NOT reset to true
      expect(tool_class.sticky).to eq(false)
    end
  end

  describe '.call' do
    it 'raises NotImplementedError on base class' do
      expect { described_class.call }.to raise_error(NotImplementedError)
    end

    it 'executes subclass implementation' do
      result = tool_class.call(name: 'world')
      expect(result[:content].first[:text]).to include('hello world')
    end
  end
end
