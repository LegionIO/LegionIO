# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/check/privacy_check'
require 'logger'
require 'stringio'

RSpec.describe Legion::CLI::Check::PrivacyCheck do
  describe '#run' do
    let(:checker) { described_class.new }
    let(:privacy_enabled) { false }
    let(:llm_settings) { { providers: {} } }

    around do |example|
      settings = Legion::Settings.get.settings
      keys = %i[llm enterprise_data_privacy client]
      previous = settings.slice(*keys)
      previous_flag = ENV.fetch('LEGION_ENTERPRISE_PRIVACY', nil)
      settings[:llm] = llm_settings
      settings[:enterprise_data_privacy] = privacy_enabled
      ENV['LEGION_ENTERPRISE_PRIVACY'] = privacy_enabled.to_s
      example.run
    ensure
      keys.each { |key| previous.key?(key) ? settings[key] = previous[key] : settings.delete(key) }
      previous_flag.nil? ? ENV.delete('LEGION_ENTERPRISE_PRIVACY') : ENV['LEGION_ENTERPRISE_PRIVACY'] = previous_flag
    end

    context 'when privacy mode is fully configured' do
      let(:privacy_enabled) { true }
      let(:llm_settings) { { providers: { bedrock: { api_key: nil }, anthropic: { api_key: nil } } } }

      it 'keeps native client reads available to the real asynchronous diagnostic writer' do
        Legion::Settings.get.settings[:client] = { name: 'privacy-test-node' }
        received = Queue.new
        receiver = Object.new
        receiver.define_singleton_method(:record) do
          received << Legion::Logging::EventBuilder.build_exception(exception: RuntimeError.new('synthetic diagnostic'), level: :warn)
        end
        output = ::Logger.new(StringIO.new)
        writer = Legion::Logging::AsyncWriter.new(output)
        expect(writer.start).to be(true)
        entry = Legion::Logging::AsyncWriter::CallEntry.new(receiver: receiver, method_name: :record, arguments: [], keywords: {}, context: {})
        expect(writer.push(entry)).to be(true)
        expect(received.pop(timeout: 2)).to include(node: 'privacy-test-node')
        expect(writer.alive?).to be(true)
        expect(writer.stop(timeout: 2)).to be(true)
      ensure
        writer&.stop(timeout: 2)
        output&.close
      end

      it 'reports flag_set as pass' do
        result = checker.run
        expect(result[:flag_set]).to eq(:pass)
      end

      it 'reports no_cloud_keys as pass when all cloud API keys are nil' do
        result = checker.run
        expect(result[:no_cloud_keys]).to eq(:pass)
      end
    end

    context 'when privacy mode is not set' do
      let(:privacy_enabled) { false }

      it 'reports flag_set as fail' do
        result = checker.run
        expect(result[:flag_set]).to eq(:fail)
      end
    end

    context 'when a cloud API key is present' do
      let(:privacy_enabled) { true }
      let(:llm_settings) { { providers: { anthropic: { api_key: 'synthetic-api-key' } } } }

      it 'reports no_cloud_keys as fail' do
        result = checker.run
        expect(result[:no_cloud_keys]).to eq(:fail)
      end
    end

    context 'when a cloud key uses vault:// reference' do
      let(:privacy_enabled) { true }
      let(:llm_settings) { { providers: { anthropic: { api_key: 'vault://secret/data/llm#key' } } } }

      it 'reports no_cloud_keys as pass (vault refs are not raw keys)' do
        result = checker.run
        expect(result[:no_cloud_keys]).to eq(:pass)
      end
    end
  end

  describe '#overall_pass?' do
    let(:checker) { described_class.new }

    it 'returns true when all probes pass' do
      allow(checker).to receive(:run).and_return({ flag_set: :pass, no_cloud_keys: :pass, no_external_endpoints: :pass })
      expect(checker.overall_pass?).to be true
    end

    it 'returns false when any probe fails' do
      allow(checker).to receive(:run).and_return({ flag_set: :fail, no_cloud_keys: :pass, no_external_endpoints: :pass })
      expect(checker.overall_pass?).to be false
    end
  end
end
