# frozen_string_literal: true

require 'legion/cli/chat_command'
require 'legion/llm'
require 'legion/tools/base'

module Legion
  module CLI
    class Chat
      module Tools
        class ProviderHealth < Legion::Tools::Base
          tool_name 'legion.provider_health'
          description 'Check published LLM provider instances and their model inventory. Shows each instance’s ' \
                      'availability. Use this when the user asks about provider status, LLM health, or routing problems.'
          input_schema({
                         type:       'object',
                         properties: {
                           provider: { type: 'string', description: 'Specific provider to check (optional)' }
                         },
                         required:   []
                       })

          def self.call(provider: nil, **)
            snapshot = Legion::LLM::Inventory.snapshot
            provider_name = provider&.strip
            filters = provider_name ? { provider_family: provider_name } : {}
            instances = Legion::LLM::Inventory.instances(snapshot: snapshot, filters: filters)
            if instances.empty?
              return provider_name ? "Provider not found: #{provider_name}" : 'No providers published.'
            end

            lines = [provider_name ? "Provider: #{provider_name}\n" : "Provider Health Report:\n"]
            instances.group_by { |instance| instance[:provider_family] }.each do |family, provider_instances|
              models = Legion::LLM::Inventory.models(snapshot: snapshot, filters: { provider_family: family })
              available = provider_instances.count { |instance| instance[:availability] == :available }
              lines << "  #{family}: #{available}/#{provider_instances.length} instances available, models=#{models.length}"
              provider_instances.each do |instance|
                lines << "    #{instance[:instance_id]}: #{instance[:availability]}"
              end
              lines << "    Models: #{models.join(', ')}" if provider_name
            end
            lines.join("\n")
          end
        end
      end
    end
  end
end
