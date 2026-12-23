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

    it 'preserves the complete content and marks an explicit runner failure' do
      data = { success: false, turns: 1, transcript: ['partial finding'], error: { code: 'history_unavailable' } }.freeze

      expect(tool_class.text_response(data)).to eq(content: [{ type: 'text', text: Legion::JSON.dump(data) }], error: true)
    end

    it 'does not reinterpret text or individual rows as a failed operation' do
      ['{"success":false}', [{ success: false }], { success: true, results: [{ success: false }] }].each do |item|
        expect(tool_class.text_response(item)).not_to have_key(:error)
      end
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
