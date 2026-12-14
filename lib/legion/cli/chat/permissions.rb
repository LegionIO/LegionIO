# frozen_string_literal: true

require 'legion/cli/chat_command'

module Legion
  module CLI
    class Chat
      module Permissions
        TIERS = if defined?(Tools::ReadFile)
                  {
                    Tools::ReadFile      => :read,
                    Tools::SearchFiles   => :read,
                    Tools::SearchContent => :read,
                    Tools::WriteFile     => :write,
                    Tools::EditFile      => :write,
                    Tools::RunCommand    => :shell
                  }.freeze
                else
                  {}.freeze
                end

        @mode = :interactive
        @extension_tiers = {}

        class << self
          attr_accessor :mode, :input, :error_output

          def auto_allow?
            %i[headless auto_approve].include?(mode)
          end

          def read_only?
            mode == :read_only
          end

          def confirm?(description)
            return false if read_only?
            return true if auto_allow?

            (error_output || $stderr).print "\e[33m#{description}\e[0m\n  Allow? [y/n] "
            response = (input || $stdin).gets&.strip&.downcase
            %w[y yes].include?(response)
          end

          def register_extension_tier(tool_class, tier)
            @extension_tiers ||= {}
            @extension_tiers[tool_class] = tier
          end

          def clear_extension_tiers!
            @extension_tiers = {}
          end

          def tier_for(tool_class)
            TIERS[tool_class] || @extension_tiers&.[](tool_class) || :read
          end

          def apply!(tool_classes)
            tool_classes.each do |klass|
              tier = tier_for(klass)
              klass.singleton_class.prepend(Gate) unless tier == :read
            end
          end
        end

        module Gate
          def call(**args)
            desc = permission_description(args)
            return error_response('Tool execution denied by user.') unless Permissions.confirm?(desc)

            super
          end

          private

          def permission_description(args)
            tier = Permissions.tier_for(self)
            case tier
            when :write
              path = args[:path] || '(unknown)'
              action = name.split('::').last.gsub(/([a-z])([A-Z])/, '\1 \2')
              "#{action}: #{path}"
            when :shell
              "Run command: #{args[:command]}"
            else
              name
            end
          end
        end
      end
    end
  end
end
