# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'SimpleCov exit handling' do
  it 'keeps a clean RSpec exit clean while preserving a prior nonzero exit' do
    expect(SimpleCov.previous_error?(0)).to be(false)
    expect(SimpleCov.previous_error?(1)).to be(true)

    allow(SimpleCov).to receive(:at_exit).and_return(-> {})
    allow(SimpleCov).to receive(:report_previous_error)

    expect(SimpleCov.run_exit_tasks(1)).to eq(1)
    expect(SimpleCov).to have_received(:report_previous_error)
  end
end
