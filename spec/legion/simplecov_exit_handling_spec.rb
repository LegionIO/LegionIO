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
    cause = SystemExit.new(1)
    cause.set_backtrace(['spec/legion/cli/failing_command_spec.rb:12:in \'Kernel#exit\'',
                         'spec/legion/cli/failing_command_spec.rb:18:in \'start\''])
    exception = SystemExit.new(1)
    allow(exception).to receive(:cause).and_return(cause)
    adapter.instance_variable_set(:@exit_exception, exception)

    expect(adapter.previous_error?(0)).to be(false)
    expect { expect(adapter.previous_error?(1)).to be(true) }
      .to output(%r{prior exit class=SystemExit status=1.*cause_frames=spec/legion/cli/failing_command_spec\.rb:12}).to_stderr

    allow(SimpleCov).to receive(:at_exit).and_return(-> {})
    allow(SimpleCov).to receive(:report_previous_error)

    expect(SimpleCov.run_exit_tasks(1)).to eq(1)
    expect(SimpleCov).to have_received(:report_previous_error)
  end
end
