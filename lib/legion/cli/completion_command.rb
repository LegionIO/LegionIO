# frozen_string_literal: true

require 'legion/cli/command'

module Legion
  module CLI
    class Completion < Legion::CLI::Command
      def self.exit_on_failure?
        true
      end

      COMPLETION_DIR = File.expand_path('../../../completions', __dir__)

      desc 'bash', 'Output bash completion script'
      long_desc <<~DESC
        Outputs the bash completion script for the legion CLI.

        Add to your shell permanently:
          echo 'source <(legion completion bash)' >> ~/.bashrc

        Or copy to the bash completions directory:
          legion completion bash > /etc/bash_completion.d/legion
      DESC
      def bash
        cli_output.puts File.read(File.join(COMPLETION_DIR, 'legion.bash'))
      end

      desc 'zsh', 'Output zsh completion script'
      long_desc <<~DESC
        Outputs the zsh completion script for the legion CLI.

        Add to a directory in your $fpath:
          legion completion zsh > "${fpath[1]}/_legion"

        Or with oh-my-zsh:
          legion completion zsh > ~/.oh-my-zsh/completions/_legion
          exec zsh
      DESC
      def zsh
        cli_output.puts File.read(File.join(COMPLETION_DIR, '_legion'))
      end

      desc 'install', 'Print shell completion installation instructions'
      def install
        shell = detect_shell
        out = Output::Formatter.new(color: true, json: false)

        out.header('Legion Shell Completion')
        out.spacer

        case shell
        when 'zsh'
          print_zsh_instructions(out)
        when 'bash'
          print_bash_instructions(out)
        else
          print_bash_instructions(out)
          out.spacer
          print_zsh_instructions(out)
        end
      end

      no_commands do
        private

        def detect_shell
          shell = ENV.fetch('SHELL', '')
          return 'zsh'  if shell.end_with?('zsh')
          return 'bash' if shell.end_with?('bash')

          nil
        end

        def print_bash_instructions(out)
          out.header('Bash')
          cli_output.puts '  # One-time (current session):'
          cli_output.puts '  source <(legion completion bash)'
          out.spacer
          cli_output.puts '  # Permanent (add to ~/.bashrc):'
          cli_output.puts "  echo 'source <(legion completion bash)' >> ~/.bashrc"
          out.spacer
          cli_output.puts '  # Or copy to completions directory:'
          cli_output.puts '  legion completion bash > /etc/bash_completion.d/legion'
        end

        def print_zsh_instructions(out)
          out.header('Zsh')
          cli_output.puts '  # One-time (current session):'
          cli_output.puts '  source <(legion completion zsh)'
          out.spacer
          cli_output.puts '  # Permanent — add to a directory in your $fpath:'
          cli_output.puts '  legion completion zsh > "${fpath[1]}/_legion"'
          out.spacer
          cli_output.puts '  # Or with oh-my-zsh:'
          cli_output.puts '  legion completion zsh > ~/.oh-my-zsh/completions/_legion'
          cli_output.puts '  exec zsh'
        end
      end
    end
  end
end
