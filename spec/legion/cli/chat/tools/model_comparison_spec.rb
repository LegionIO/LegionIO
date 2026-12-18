# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/chat/tools/model_comparison'

RSpec.describe Legion::CLI::Chat::Tools::ModelComparison do
  subject(:tool) { described_class }

  before do
    allow(Legion::Settings).to receive(:dig).with(:llm, :pricing).and_return(
      {
        'claude-sonnet-4-6' => { input: 3.0, output: 15.0 },
        'gpt-4o-mini'       => { input: 0.15, output: 0.60 }
      }
    )
  end

  describe '#execute' do
    it 'returns comparison table for all models' do
      result = tool.call
      expect(result).to include('Model Comparison')
      expect(result).to include('gpt-4o-mini')
      expect(result).to include('claude-sonnet-4-6')
    end

    it 'filters by model name substring' do
      result = tool.call(models: 'claude')
      expect(result).to include('claude-sonnet-4-6')
      expect(result).not_to include('gpt-4o-mini')
    end

    it 'filters disk-loaded (symbol-keyed) pricing without crashing' do
      allow(Legion::Settings).to receive(:dig).with(:llm, :pricing).and_return(
        {
          'claude-sonnet-4-6': { input: 3.0, output: 15.0 },
          'gpt-4o-mini':       { input: 0.15, output: 0.60 }
        }
      )

      result = tool.call(models: 'claude')
      expect(result).to include('claude-sonnet-4-6')
      expect(result).not_to include('gpt-4o-mini')
    end

    it 'returns no matching message for unknown model' do
      result = tool.call(models: 'nonexistent-model-xyz')
      expect(result).to eq('No matching models found.')
    end

    it 'includes cost estimate' do
      result = tool.call(tokens: 5000)
      expect(result).to include('5000 input')
      expect(result).to include('Est. Cost')
    end

    it 'shows price ratio when multiple models compared' do
      result = tool.call
      expect(result).to include('more expensive than')
    end

    it 'uses settings pricing when available' do
      allow(Legion::Settings).to receive(:dig).with(:llm, :pricing).and_return(
        { 'test-model' => { input: 1.0, output: 2.0 } }
      )

      result = tool.call
      expect(result).to include('test-model')
    end
  end
end
