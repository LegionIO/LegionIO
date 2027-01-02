# frozen_string_literal: true

require_relative 'absorbers'
require_relative 'builders/absorbers'
require_relative 'builders/actors'
require_relative 'builders/helpers'
require_relative 'builders/hooks'
require_relative 'builders/routes'
require_relative 'builders/runners'
require_relative 'builders/skills'

require_relative 'helpers/segments'
require_relative 'helpers/core'
require_relative 'helpers/task'
require_relative 'helpers/logger'
require_relative 'helpers/lex'
require_relative 'helpers/transport'
require_relative 'helpers/data'
require_relative 'helpers/cache'

begin
  require 'legion/llm/helpers/llm'
rescue LoadError => e
  Legion::Logging.debug "Extensions::Core: legion-llm helpers not available: #{e.message}"
end

begin
  require_relative 'helpers/llm'
rescue LoadError => e
  Legion::Logging.debug "Extensions::Core: local llm helper not available: #{e.message}"
end

begin
  require_relative 'helpers/knowledge'
rescue LoadError => e
  Legion::Logging.debug "Extensions::Core: knowledge helper not available: #{e.message}"
end

require_relative 'actors/base'
require_relative 'actors/every'
require_relative 'actors/loop'
require_relative 'actors/once'
require_relative 'actors/poll'
require_relative 'actors/subscription'
require_relative 'actors/nothing'
require_relative 'hooks/base'

module Legion
  module Extensions
    module Core
      include Legion::Extensions::Helpers::Transport
      include Legion::Extensions::Helpers::Lex
      include Legion::Extensions::Helpers::Knowledge if defined?(Legion::Extensions::Helpers::Knowledge)

      include Legion::Extensions::Builder::Absorbers
      include Legion::Extensions::Builder::Runners
      include Legion::Extensions::Builder::Helpers
      include Legion::Extensions::Builder::Actors
      include Legion::Extensions::Builder::Hooks
      include Legion::Extensions::Builder::Routes
      include Legion::Extensions::Builder::Skills

      def autobuild
        Legion::Logging.debug "[Core] autobuild start: #{name}"
        @actors = {}
        @meta_actors = {}
        @runners = {}
        @helpers = []

        @queues = {}
        @exchanges = {}
        @messages = {}
        build_settings
        build_transport
        if Legion::Settings[:data][:connected] && (data_required? || data_migrations_available?)
          Legion::Logging.debug "[Core] building data for #{name}"
          build_data
        end
        build_helpers
        build_runners
        generate_messages_from_definitions
        build_absorbers
        build_actors
        build_hooks
        build_routes
        build_skills if skills_required?
        Legion::Logging.debug "[Core] autobuild complete: #{name}"
      end

      def data_required?
        false
      end

      def data_migrations_available?
        Dir[File.join(extension_path.to_s, 'data', 'migrations', '*.rb')].any?
      rescue StandardError => e
        log.debug "[Core] data migration discovery failed for #{name}: #{e.message}" if defined?(log)
        false
      end

      def transport_required?
        true
      end

      def cache_required?
        false
      end

      def crypt_required?
        false
      end

      def vault_required?
        false
      end

      def llm_required?
        false
      end

      def skills_required?
        false
      end

      def remote_invocable?
        parent = bundled_parent
        parent ? parent.remote_invocable? : true
      end

      def mcp_tools?
        parent = bundled_parent
        parent ? parent.mcp_tools? : true
      end

      # Only a bundled component inherits defaults. Independently packaged
      # extensions may share the namespace, and each can declare its own policy.
      def bundled_parent
        return if segments.length < 2

        parent = Object.const_get(name.rpartition('::').first, false)
        return unless parent.is_a?(Legion::Extensions::Core)

        parent if extension_path && File.dirname(extension_path) == parent.extension_path
      end
      private :bundled_parent

      def mcp_tools_deferred?
        true
      end

      def sticky_tools?
        true
      end

      def trigger_words
        lex_name.split('_')
      end

      # Auto-generate AMQP message classes for each runner method that has a definition.
      # Explicit Messages::* classes in the transport directory take precedence.
      # Runs after build_runners so definitions are populated.
      def generate_messages_from_definitions
        ctx = message_generation_context
        return unless ctx

        @runners.each do |runner_name, attr|
          generate_runner_messages(ctx, runner_name, attr)
        end
      rescue StandardError => e
        log.warn "[Core] generate_messages_from_definitions failed: #{e.message}" if defined?(log)
      end

      def message_generation_context
        return unless defined?(Legion::Transport::Message)
        return unless lex_class.const_defined?('Transport', false)

        transport_mod = lex_class::Transport
        return unless transport_mod.const_defined?('Messages', false) && transport_mod.const_defined?('Exchanges', false)

        default_exch = transport_mod.default_exchange
        { messages_mod: transport_mod::Messages, default_exch: default_exch, prefix: amqp_prefix }
      rescue StandardError
        nil
      end

      def generate_runner_messages(ctx, runner_name, attr)
        runner_module = attr[:runner_module]
        return unless runner_module.respond_to?(:definitions)

        runner_module.definitions.each_key do |method_name|
          sanitized = method_name.to_s.delete('?!')
          const_name = "#{camelize(runner_name)}#{camelize(sanitized)}"
          next if ctx[:messages_mod].const_defined?(const_name, false)

          rk_value = "#{ctx[:prefix]}.runners.#{runner_name}.#{method_name}"
          ctx[:messages_mod].const_set(const_name, Class.new(Legion::Transport::Message) do
            define_method(:exchange) { ctx[:default_exch] }
            define_method(:routing_key) { rk_value }
          end)
        end
      rescue StandardError => e
        log.warn "[Core] message generation error for #{runner_name}: #{e.message}" if defined?(log)
      end

      def camelize(name)
        name.to_s.split('_').collect(&:capitalize).join
      end

      def build_data
        Legion::Logging.debug "[Core] build_data: #{name}"
        auto_generate_data
        lex_class::Data.build
        Legion::Logging.info "[Core] data built: #{name}"
      end

      def build_transport
        if File.exist? "#{extension_path}/transport/autobuild.rb"
          require "#{extension_path}/transport/autobuild"
          extension_class::Transport::AutoBuild.build
          log.warn 'still using transport::autobuild, please upgrade'
          return
        end

        if File.exist? "#{extension_path}/transport.rb"
          require "#{extension_path}/transport"
          unless extension_class::Transport.respond_to?(:build)
            log.warn "#{extension_class}::Transport does not respond to build, auto-generating"
            auto_generate_transport
          end
        else
          auto_generate_transport
        end
        extension_class::Transport.build
      end

      def build_settings
        target = extension_settings_target
        merge_extension_defaults!(target, Legion::Settings[:default_extension_settings] || {})
        merge_extension_defaults!(target, default_settings)
      end

      def default_settings
        {}
      end

      def auto_generate_transport
        require 'legion/extensions/transport'
        log.debug 'running meta magic to generate a transport base class'
        if lex_class.const_defined?(:Transport, false)
          mod = lex_class.const_get(:Transport, false)
          mod.extend(Legion::Extensions::Transport) unless mod.respond_to?(:build)
        else
          lex_class.const_set(:Transport, Module.new { extend Legion::Extensions::Transport })
        end
      end

      def auto_generate_data
        require 'legion/extensions/data'
        log.debug 'running meta magic to generate a data base class'
        if lex_class.const_defined?(:Data, false)
          mod = lex_class.const_get(:Data, false)
          mod.extend(Legion::Extensions::Data) unless mod.respond_to?(:build)
        else
          lex_class.const_set(:Data, Module.new { extend Legion::Extensions::Data })
        end
      rescue StandardError => e
        handle_exception(e, lex: lex_name, operation: 'auto_generate_data')
      end

      def deep_dup_settings_value(value)
        case value
        when Hash
          value.each_with_object({}) do |(key, nested), duplicated|
            duplicated[key.to_sym] = deep_dup_settings_value(nested)
          end
        when Array
          value.map { |item| deep_dup_settings_value(item) }
        else
          value.dup
        end
      rescue TypeError
        value
      end

      def extension_settings_target
        settings_path.reduce(Legion::Settings[:extensions]) do |current, key|
          current[key] = {} unless current[key].is_a?(Hash)
          current[key]
        end
      end

      def merge_extension_defaults!(target, defaults)
        defaults.each do |key, value|
          key = key.to_sym
          target[key] = if target.key?(key)
                          merge_extension_default_value(deep_dup_settings_value(value), target[key])
                        else
                          deep_dup_settings_value(value)
                        end
        end
      end

      def merge_extension_default_value(default_value, current_value)
        merge_extension_defaults!(current_value, default_value) if default_value.is_a?(Hash) && current_value.is_a?(Hash)
        current_value
      end
    end
  end
end
