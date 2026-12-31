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

  it 'keeps reactor usage and confirmed gains while omitting all private selection and proposal identities' do
    client = double('growth')
    stub_const('Legion::Extensions::MindGrowth::Client', Class.new)
    allow(Legion::Extensions::MindGrowth::Client).to receive(:new).and_return(client)
    state = { model_invocations: { count: 1 }, tokens: { observed_total_tokens: 57, coverage_complete: true },
              gain: { reported: true }, weakness_id: 'private' }
    allow(client).to receive(:growth_status).and_return(
      proposals: { draft: 'private' }, reactor: { available: true, controller: state, trials: [{ reserved: true, gain: { reported: false } }] }
    )
    policy = { enabled: true, autonomous_build: true, canary: nil, local_verification: { enrollment: { job: {} } } }
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      result = described_class.collect_mind_growth
      expect(result).to include(available: true, bound_trials: 1, reserved_trials: 1, reported_gains: 1)
      expect(result[:usage]).to eq([{ requests: 1, observed_tokens: 57, complete: true, reserved: false },
                                    { requests: nil, observed_tokens: nil, complete: false, reserved: true }])
      expect(result.inspect).not_to include('private')
    end
  end

  it 'does not run operator canaries when collecting service stats' do
    stub_const('Legion::Extensions::MindGrowth::Client', Class.new)
    expect(Legion::Extensions::MindGrowth::Client).not_to receive(:new)
    policy = { enabled: true, autonomous_build: true, canary: { source: 'operator' }, contract_preparation: { route: {} } }
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      expect(described_class.collect_mind_growth).to eq(available: false)
    end
  end

  it 'keeps verified history visible while new enrollment is held' do
    client = double('growth history')
    stub_const('Legion::Extensions::MindGrowth::Client', Class.new)
    allow(Legion::Extensions::MindGrowth::Client).to receive(:new).and_return(client)
    expect(client).to receive(:growth_status).once.and_return(
      reactor:    { available: true, controller: {}, trials: Array.new(5) { { gain: { reported: false } } } },
      enrollment: { status: :held, reason: :invalid_successor_enrollment, base_path: 'not-public' }
    )
    expect(Legion::Runner).not_to receive(:run)
    policy = { enabled: true, autonomous_build: true, canary: nil,
               local_verification: { enrollment: { base_path: 'private-base', context_scope: {} } } }
    Legion::Settings.with_overlay(extensions: { mind_growth: policy }) do
      result = described_class.collect_mind_growth
      expect(result).to include(available: true, bound_trials: 5,
                                enrollment: { status: :held, reason: :invalid_successor_enrollment })
      expect(result.inspect).not_to include('not-public', 'private-base')
    end
  end
end
