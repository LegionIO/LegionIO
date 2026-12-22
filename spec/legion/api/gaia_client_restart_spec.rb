# frozen_string_literal: true

require 'spec_helper'
require_relative '../../support/gaia_client_restart'

RSpec.describe GaiaClientRestart do
  it 'changes the first provider check after real client histories, a restart, and a scoped correction' do
    results = described_class.run
    expect(results.fetch(:original)).to eq([%w[rollback concise], %w[upgrade detailed]])
    expect(results.fetch(:replica)).to eq(results.fetch(:original))
    expect(results.fetch(:swapped)).to eq(results.fetch(:original).reverse)
    expect(results.fetch(:interpreted)).to eq(2)
    expect(results.fetch(:loopback)).to be(true)
  end
end
