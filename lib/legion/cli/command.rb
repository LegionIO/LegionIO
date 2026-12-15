# frozen_string_literal: true

require 'thor'
require 'legion/cli/output'
require 'legion/cli/stream_shell'

module Legion
  module CLI
    class Command < Thor
      def self.start(given_args = ARGV, config = {})
        if config[:input] || config[:output] || config[:error_output]
          config[:shell] ||= Legion::CLI::StreamShell.new(**config.slice(:input, :output, :error_output))
        end
        super
      end

      no_commands do
        def initialize(args = [], local_options = {}, config = {})
          @cli_input = config[:input]
          @cli_output = config[:output]
          @cli_error_output = config[:error_output]
          config[:shell] ||= Legion::CLI::StreamShell.new(**config.slice(:input, :output, :error_output)) if @cli_input || @cli_output || @cli_error_output
          super
        end

        def cli_input
          @cli_input || $stdin
        end

        def cli_output
          @cli_output || $stdout
        end

        def cli_error_output
          @cli_error_output || $stderr
        end

        def formatter
          @formatter ||= Legion::CLI::Output::Formatter.new(
            json: options[:json], color: !options[:no_color], output: @cli_output
          )
        end

        protected

        def _shared_configuration
          super.merge(input: @cli_input, output: @cli_output, error_output: @cli_error_output)
        end
      end
    end
  end
end
