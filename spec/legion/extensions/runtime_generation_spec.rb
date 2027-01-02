# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions'

RSpec.describe Legion::Extensions, 'lifecycle generation publication' do
  let(:registry) { Legion::Extensions::HandleRegistry.new }
  let(:entry) { { gem_name: 'lex-example', version: '1.2.3' } }

  around do |example|
    loaded = described_class.instance_variable_get(:@loaded_extensions)
    described_class.instance_variable_set(:@loaded_extensions, [])
    Legion::Settings.with_overlay(extensions: { parallel_pool_size: 1 }) { example.run }
  ensure
    described_class.instance_variable_set(:@loaded_extensions, loaded)
  end

  before do
    allow(described_class).to receive(:extension_handle_registry).and_return(registry)
    allow(Legion::Transport::Connection).to receive_messages(open_build_session: nil, close_build_session: nil)
  end

  it 'publishes the current load through existing catalog and registration owners' do
    allow(described_class).to receive(:load_extension).and_return(true)
    expect(Legion::Extensions::Catalog).to receive(:transition).with('lex-example', :loaded)
    expect(described_class).to receive(:register_in_registry).with(gem_name: 'lex-example', version: '1.2.3')
    described_class.load_extensions_parallel([entry])
    expect(registry.fetch('lex-example').state).to eq(:loaded)
    expect(described_class.instance_variable_get(:@loaded_extensions)).to eq(['lex-example'])
  end

  it 'cannot mark a same-name same-version replacement loaded from an older completion' do
    allow(described_class).to receive(:load_extension) do
      registry.register('lex-example', active_version: '1.2.3', state: :registered)
      true
    end
    expect(Legion::Extensions::Catalog).not_to receive(:transition)
    expect(described_class).not_to receive(:register_in_registry)
    described_class.load_extensions_parallel([entry])
    expect(registry.fetch('lex-example').state).to eq(:registered)
    expect(described_class.instance_variable_get(:@loaded_extensions)).to be_empty
  end

  it 'propagates programming errors while closing the existing build session' do
    allow(described_class).to receive(:load_extension).and_raise(ArgumentError, 'invalid declaration')
    expect(Legion::Transport::Connection).to receive(:close_build_session)
    expect { described_class.load_extensions_parallel([entry]) }.to raise_error(ArgumentError, 'invalid declaration')
  end
end
