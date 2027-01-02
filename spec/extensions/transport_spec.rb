# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/transport'

RSpec.describe Legion::Extensions::Transport, 'automatic dead-letter exchange' do
  let(:primary_options) { { type: 'direct', durable: true, arguments: { 'alternate-exchange' => 'unrouted' } } }
  let(:primary) do
    options = primary_options
    Class.new(Legion::Transport::Exchange) do
      def exchange_name = 'lex.example'
      define_method(:exchange_options) { options }
    end
  end
  let(:transport) do
    namespace = stub_const('DeadLetterExampleTransport', Module.new)
    namespace.const_set(:Exchanges, Module.new)
    exchange = primary
    Object.new.extend(described_class).tap do |owner|
      owner.define_singleton_method(:remote_invocable_extension?) { true }
      owner.define_singleton_method(:transport_class) { namespace }
      owner.define_singleton_method(:default_exchange) { exchange }
    end
  end

  before do
    # Keep native declaration preparation and replace only broker I/O.
    allow_any_instance_of(Legion::Transport::CONNECTOR::Exchange).to receive(:initialize)
    allow_any_instance_of(Legion::Transport::Exchange).to receive(:channel).and_return(Object.new)
    allow(Legion::Transport::Connection::Recovery).to receive(:retain_declaration)
    allow(Legion::Transport::Connection).to receive(:with_binding_channel).and_yield(Object.new)
  end

  it 'keeps the custom primary type and other options while generating native fanout' do
    generated = transport.auto_create_dlx_exchange
    original = primary.new

    expect(original.instance_variable_get(:@type)).to eq('direct')
    expect(generated.instance_variable_get(:@type)).to eq('fanout')
    expect(generated.instance_variable_get(:@declaration_name)).to end_with('lex.example.dlx')
    expect(generated.instance_variable_get(:@declaration_options)).to include(durable: true, arguments: primary_options[:arguments])
    expect(primary_options[:type]).to eq('direct')
  end

  it 'preserves an explicitly supplied dead-letter exchange class and type' do
    explicit = Class.new(primary) do
      def exchange_name = 'lex.example.custom-dlx'
      def exchange_options = { type: 'headers', durable: true }
    end
    transport.transport_class::Exchanges.const_set(:Dlx, explicit)

    generated = transport.auto_create_dlx_exchange
    expect(generated).to be_a(explicit)
    expect(generated.instance_variable_get(:@type)).to eq('headers')
    expect(generated.instance_variable_get(:@declaration_name)).to end_with('lex.example.custom-dlx')
  end
end
