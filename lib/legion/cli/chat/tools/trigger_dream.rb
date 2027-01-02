# frozen_string_literal: true

require 'legion/cli/chat_command'
require 'legion/cli/error'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/tools/base'

module Legion
  module CLI
    class Chat
      module Tools
        class TriggerDream < Legion::Tools::Base
          include Legion::Logging::Helper

          tool_name 'legion.trigger_dream'
          description 'Use trigger to request a scheduled GAIA review or journal to inspect review status without journal text. Requires local chat.'
          input_schema({
                         type: 'object', additionalProperties: false,
                         properties: { action: { type: 'string', enum: %w[trigger journal], default: 'trigger' } }
                       })

          # Registry entries have no conversation or trusted owner client.
          def self.call(**)
            'Review unavailable outside an interactive local chat. Use legionio dream or legion gaia mind.'
          end

          def initialize(client:, **)
            require 'legion/cli/chat/permissions'
            super()
            @client = client
          end

          def tool_name = self.class.tool_name
          def description = self.class.description
          def parameters = self.class.input_schema

          def call(action: 'trigger', **extra)
            return 'Choose only trigger or journal.' unless extra.empty? && %w[trigger journal].include?(action)
            return self.class.call unless @client && $stdin.tty? && Permissions.mode != :headless

            operation = action == 'trigger' ? 'Request a scheduled GAIA review' : 'Read GAIA review status'
            return 'Tool execution denied by user.' unless Permissions.confirm?(operation)

            report = action == 'trigger' ? @client.dream_receipt : @client.dream_progress
            Legion::JSON.dump(report)
          rescue Legion::CLI::Error => e
            handle_exception(e, level: :warn, operation: :dream_tool)
            e.message
          end
        end
      end
    end
  end
end
