# frozen_string_literal: true

require 'legion/cli/command'

module Legion
  module CLI
    class Acp < Legion::CLI::Command
      def self.exit_on_failure?
        true
      end

      desc 'stdio', 'Start ACP agent with stdio transport (default)'
      def stdio
        require 'legion/extensions/acp'

        transport = Legion::Extensions::Acp::Transport::Stdio.new
        agent     = Legion::Extensions::Acp::Runners::Agent.new(transport: transport)

        transport.log('LegionIO ACP agent started (stdio)')

        setup_llm if llm_available?

        transport.run { |msg| agent.dispatch(msg) }
      end

      default_command :stdio

      no_commands do
        private

        def llm_available?
          require 'legion/llm'
          true
        rescue LoadError => e
          Legion::Logging.debug("AcpCommand#llm_available? legion-llm not available: #{e.message}") if defined?(Legion::Logging)
          false
        end

        def setup_llm
          require 'legion/cli/connection'
          Connection.ensure_settings
          Connection.ensure_llm
        rescue StandardError => e
          Legion::Logging.warn("AcpCommand#setup_llm failed: #{e.message}") if defined?(Legion::Logging)
          cli_error_output.puts "[lex-acp] LLM setup failed: #{e.message} — running without prompt support"
        end
      end
    end
  end
end
