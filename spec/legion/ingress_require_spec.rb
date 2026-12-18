# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'legion/ingress'

RSpec.describe 'Ingress loading and error classification' do
  it 'loads Registry exception constants when ingress is required in an isolated process' do
    source = <<~RUBY
      require 'legion/ingress'
      abort unless defined?(Legion::DigitalWorker::Registry::WorkerNotFound)
      abort unless defined?(Legion::DigitalWorker::Registry::InsufficientConsent)
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', source, chdir: File.expand_path('../..', __dir__))

    expect(status).to be_success, "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
  end

  it 'does not relabel a runner body NameError as invalid_runner' do
    allow(Legion::Runner).to receive(:run).and_raise(NameError, 'body constant missing')

    expect do
      Legion::Ingress.run(payload: {}, runner_class: 'Legion::Test::Runners::Example', function: :do_work,
                          generate_task: false)
    end.to raise_error(NameError, 'body constant missing')
  end
end
