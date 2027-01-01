# frozen_string_literal: true

require 'rspec'
require 'simplecov'
SimpleCov.start
require_relative 'support/simplecov_exit_diagnostics'
if ENV['CI'] == 'true' && !SimpleCov.singleton_class.ancestors.include?(Legion::SpecSupport::SimpleCovExitDiagnostics)
  SimpleCov.singleton_class.prepend(Legion::SpecSupport::SimpleCovExitDiagnostics)
end
require 'bundler/setup'
require 'legion'
require 'legion/service'
require 'legion/logging'

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
end

require 'thor'
RSpec::Mocks::AnyInstance::Recorder.prepend(Module.new do
  private

  %i[observe! mark_invoked! restore_original_method! remove_dummy_method!].each do |meth|
    define_method(meth) do |method_name|
      return super(method_name) unless @klass < Thor

      @klass.no_commands_context.enter { super(method_name) }
    end
  end
end)
