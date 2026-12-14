# frozen_string_literal: true

require 'thor'
require 'io/console'

module Legion
  module CLI
    class StreamShell < Thor::Shell::Color
      def initialize(input: nil, output: nil, error_output: nil)
        super()
        @input = input
        @output = output
        @error_output = error_output
      end

      protected

      def stdout
        @output || super
      end

      def stderr
        @error_output || super
      end

      def ask_simply(statement, color, options)
        default = options[:default]
        message = [statement, ("(#{default})" if default), nil].uniq.join(' ')
        stdout.print(prepare_message(message, *color))
        stdout.flush
        input = @input || $stdin
        result = if options[:echo] == false && input.tty? && input.respond_to?(:noecho)
                   input.noecho(&:gets)
                 else
                   input.gets
                 end
        return unless result

        stdout.puts if options[:echo] == false && input.tty?
        result = result.strip
        default && result.empty? ? default : result
      end
    end
  end
end
