# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'SimpleCov exit handling' do
  let(:adapter_class) do
    Class.new do
      def previous_error?(status)
        status == 1
      end
    end
  end

  it 'keeps a clean RSpec exit clean while preserving and diagnosing a prior nonzero exit' do
    adapter_class.prepend(Legion::SpecSupport::SimpleCovExitDiagnostics)
    adapter = adapter_class.new
    adapter.instance_variable_set(:@exit_exception, SystemExit.new(1))

    expect(adapter.previous_error?(0)).to be(false)
    expect { expect(adapter.previous_error?(1)).to be(true) }
      .to output(/prior exit class=SystemExit status=1.*cause_class=/).to_stderr

    allow(SimpleCov).to receive(:at_exit).and_return(-> {})
    allow(SimpleCov).to receive(:report_previous_error)

    expect(SimpleCov.run_exit_tasks(1)).to eq(1)
    expect(SimpleCov).to have_received(:report_previous_error)
  end
end
