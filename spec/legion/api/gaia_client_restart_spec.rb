# frozen_string_literal: true

require 'spec_helper'
require_relative '../../support/gaia_client_restart'

RSpec.describe GaiaClientRestart do
  it 'resolves the same correction against opposite delivered answers and retains only the chosen checks after restart' do
    expect(described_class.dialogue).to eq(['upgrade', 'rollback', 'upgrade', nil])
  end

  it 'anticipates the alternative after three questions about the check the assistant did not recommend' do
    expect(described_class.inquiries).to eq(%w[upgrade rollback])
  end

  it 'changes the first provider check after real client histories, a restart, and a scoped correction' do
    results = described_class.run
    expect(results.fetch(:original)).to eq([%w[rollback concise], %w[upgrade detailed]])
    expect(results.fetch(:replica)).to eq(results.fetch(:original))
    expect(results.fetch(:swapped)).to eq(results.fetch(:original).reverse)
    expect(results.fetch(:corrected)).to include(focus: 'upgrade', verbosity: 'detailed')
    expect(results.fetch(:interpreted)).to eq(2)
    expect(results.fetch(:loopback)).to be(true)
    expect(results.fetch(:coldstart)).to include(first: 'irrigation calendar', control: 'harvest inventory')
    expect(results.fetch(:graduation)).to include(accepted: 3, graduated: true)
    expect(results.fetch(:after_removal)).to include(remaining: 'harvest inventory')
    { stale_contract: 'fixture_replay', stale_sample: 'contract_diff' }.each do |name, method|
      agent = results.fetch(:shared).fetch(name)
      expect(agent.fetch(:intent)).to include(requests: 3)
      expect(agent.fetch(:measure)).to include(journals: 3, checks: 2)
      expect(agent.fetch(:apply)).to include(methods: [method, method, nil])
      expect(agent.fetch(:withdrawn)).to include(eligible: 0)
      expect(agent.fetch(:observed)).to include(checks: 2, choices: [['rollback', method], ['upgrade', method]])
    end
  end
end
