# frozen_string_literal: true

require 'spec_helper'
require 'legion/api/stats'

RSpec.describe Legion::API::Routes::Stats do
  before do
    Legion::Extensions.reset_runtime_handles!
    Legion::Extensions.instance_variable_set(:@loaded_extensions, %w[legacy-only])
  end

  after do
    Legion::Extensions.reset_runtime_handles!
    Legion::Extensions.instance_variable_set(:@loaded_extensions, nil)
  end

  it 'counts loaded and running extensions from runtime handles instead of ivars' do
    Legion::Extensions.register_extension_handle('lex-loaded', state: :loaded)
    Legion::Extensions.register_extension_handle('lex-running', state: :running)

    stats = described_class.collect_extensions

    expect(stats[:loaded]).to eq(2)
    expect(stats[:running]).to eq(1)
  end

  it 'projects provider health from the inventory snapshot' do
    llm = Module.new do
      def self.started? = true
      def self.settings = { default_model: 'test-model', default_provider: :test, pipeline_enabled: true }
    end
    inventory = Module.new do
      def self.snapshot = :snapshot

      def self.instances(snapshot:, filters: {})
        raise 'unexpected snapshot' unless snapshot == :snapshot && filters.empty?

        [{ provider_family: :test, instance_id: 'default', availability: :ready }]
      end
    end
    stub_const('Legion::LLM', llm)
    stub_const('Legion::LLM::Router', Module.new)
    stub_const('Legion::LLM::Inventory', inventory)

    stats = described_class.collect_llm

    expect(stats[:provider_health]).to eq(
      'test/default' => { availability: 'ready' }
    )
  end
end
