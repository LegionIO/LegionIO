# frozen_string_literal: true

require 'legion/mcp/tool_result'

module Legion
  module Tools
    module Discovery
      # Extension/runner pairs that should always be loaded (not deferred)
      # nil means all runners for that extension; array means specific runners only
      ALWAYS_LOADED = {
        'apollo' => ['knowledge'],
        'eval'   => ['evaluation']
      }.freeze

      class << self
        def log
          Legion::Logging.respond_to?(:logger) ? Legion::Logging.logger : nil
        end

        def handle_exception(err, **opts)
          log&.warn("[Tools::Discovery] #{opts[:operation]}: #{err.message}")
        end

        def discover_and_register
          return unless defined?(Legion::Extensions)

          exts = loaded_extensions
          log&.info("[Tools::Discovery] scanning #{exts.size} extensions")

          Registry.clear_discovered
          exts.each do |ext, owner|
            discover_runners(ext, owner: owner)
          rescue StandardError => e
            handle_exception(e, level: :warn, handled: true, operation: :discovery_process_extension)
          end

          log&.info(
            "[Tools::Discovery] done: always=#{Registry.tools.size} " \
            "deferred=#{Registry.deferred_tools.size}"
          )
        end

        private

        def loaded_extensions
          if Legion::Extensions.respond_to?(:loaded_extension_modules)
            modules = Array(Legion::Extensions.loaded_extension_modules).to_h { |ext| [ext, nil] }
            modules.merge(Legion::Extensions.bundled_tool_modules)
          else
            Legion::Extensions.constants(false).filter_map do |const_name|
              mod = Legion::Extensions.const_get(const_name, false)
              next nil unless mod.is_a?(Module) && mod.respond_to?(:runner_modules)

              mod
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: true, operation: :discovery_loaded_extensions)
              nil
            end
          end
        end

        def discover_runners(ext, owner: nil)
          return unless ext.respond_to?(:runner_modules)

          path = ext.settings_path if ext.respond_to?(:settings_path)
          return if path && Legion::Extensions.respond_to?(:enabled_path?) && !Legion::Extensions.enabled_path?(settings_path: path)

          ext.runner_modules.each do |runner_mod|
            next unless runner_mod.respond_to?(:settings) && runner_mod.settings.is_a?(Hash)
            next unless resolve_mcp_tools_enabled(ext, runner_mod)

            functions = runner_mod.settings[:functions]
            functions = synthesize_functions(ext, runner_mod) if functions.nil? || functions.empty?
            next if functions.nil? || functions.empty?

            is_deferred = resolve_deferred(ext, runner_mod)
            functions.each do |func_name, meta|
              register_function(ext, runner_mod, func_name, meta, deferred: is_deferred, owner: owner)
            end
          end
        end

        def synthesize_functions(ext, runner_mod)
          return {} unless ext.respond_to?(:runners) && ext.runners.is_a?(Hash)

          runner_entry = ext.runners.values.find { |r| r[:runner_module] == runner_mod }
          return {} unless runner_entry&.dig(:class_methods).is_a?(Hash)

          runner_entry[:class_methods].each_with_object({}) do |(method_name, method_info), funcs|
            defn = runner_mod.respond_to?(:definition_for) ? runner_mod.definition_for(method_name) : nil
            funcs[method_name] = {
              desc:    defn&.dig(:desc) || method_name.to_s,
              options: build_schema_from_args(method_info[:args]),
              args:    method_info[:args]
            }
          end
        end

        def build_schema_from_args(args)
          return {} if args.nil? || args.empty?

          properties = {}
          required = []

          args.each do |type, name|
            next if name.nil? || %i[keyrest rest block nokey].include?(type)

            param_name = name.to_s
            properties[param_name] = {}
            required << param_name if %i[req keyreq].include?(type)
          end

          return {} if properties.empty?

          schema = { properties: properties }
          schema[:required] = required unless required.empty?
          schema
        end

        def register_function(ext, runner_mod, func_name, meta, **options)
          defn = runner_mod.respond_to?(:definition_for) ? runner_mod.definition_for(func_name) : nil

          ext_default = ext.respond_to?(:mcp_tools?) ? ext.mcp_tools? : true
          return unless resolve_exposed(defn, meta, ext_default)

          requires = defn&.dig(:requires)&.map(&:to_s) || meta[:requires]
          return unless deps_satisfied?(requires)

          tool_class = build_tool_class(
            ext: ext, runner_mod: runner_mod, func_name: func_name,
            meta: meta, defn: defn, deferred: options[:deferred]
          )
          return if Legion::Settings::Extensions.find_tool(tool_class.tool_name)
          return unless Legion::Tools::Registry.register(tool_class)

          register_in_settings_extensions(tool_class, ext, runner_mod, **options)
          record_tool_owner(ext, tool_class, owner: options[:owner])
        end

        def resolve_mcp_tools_enabled(ext, runner_mod)
          return runner_mod.mcp_tools? if runner_mod.respond_to?(:mcp_tools?)

          ext.respond_to?(:mcp_tools?) ? ext.mcp_tools? : true
        end

        def resolve_deferred(ext, runner_mod)
          ext_name = derive_extension_name(ext)
          runner_name = derive_runner_snake(runner_mod)
          if ALWAYS_LOADED.key?(ext_name)
            runners = ALWAYS_LOADED[ext_name]
            return false if runners.nil? || runners.include?(runner_name)
          end

          return runner_mod.mcp_tools_deferred? if runner_mod.respond_to?(:mcp_tools_deferred?)

          ext.respond_to?(:mcp_tools_deferred?) ? ext.mcp_tools_deferred? : true
        end

        def resolve_exposed(defn, meta, ext_default)
          return defn[:mcp_exposed] unless defn.nil? || defn[:mcp_exposed].nil?
          return meta[:expose] unless meta[:expose].nil?

          ext_default
        end

        def deps_satisfied?(deps)
          return true if deps.nil? || deps.empty?

          deps.all? do |dep|
            parts = dep.delete_prefix('::').split('::').reject(&:empty?)
            current = Object
            parts.all? do |part|
              current.const_defined?(part, false) ? (current = current.const_get(part, false)) && true : false
            end
          end
        end

        def build_tool_class(ext:, runner_mod:, func_name:, meta:, defn:, deferred:) # rubocop:disable Metrics/ParameterLists
          attrs = tool_attributes(ext, runner_mod, func_name, meta, defn, deferred)
          create_tool_class(attrs, runner_mod, func_name, symbol_inputs: definition_symbol_inputs(definition: defn))
        end

        def tool_attributes(ext, runner_mod, func_name, meta, defn, deferred) # rubocop:disable Metrics/ParameterLists
          ext_name = derive_extension_name(ext)
          runner_snake = derive_runner_snake(runner_mod)
          {
            tool_name:     defn&.dig(:mcp_prefix) || "legion-#{ext_name}-#{runner_snake}-#{func_name}",
            description:   meta[:desc] || defn&.dig(:desc) || "#{ext_name}##{func_name}",
            input_schema:  defn&.dig(:inputs)&.any? ? schema_from_definition_inputs(defn[:inputs]) : normalize_schema(meta[:options]),
            mcp_category:  defn&.dig(:mcp_category),
            mcp_tier:      defn&.dig(:mcp_tier),
            deferred:      deferred,
            ext_name:      ext_name,
            runner_snake:  runner_snake,
            trigger_words: merge_trigger_words(ext, runner_mod),
            sticky:        ext.respond_to?(:sticky_tools?) ? ext.sticky_tools? == true : true
          }
        end

        def create_tool_class(attrs, runner_ref, func_ref, symbol_inputs: [])
          Class.new(Legion::Tools::Base) do
            tool_name attrs[:tool_name]
            description attrs[:description]
            input_schema(attrs[:input_schema])
            deferred(attrs[:deferred])
            extension(attrs[:ext_name])
            runner(attrs[:runner_snake])
            mcp_category(attrs[:mcp_category]) if attrs[:mcp_category]
            mcp_tier(attrs[:mcp_tier]) if attrs[:mcp_tier]
            trigger_words(attrs[:trigger_words])
            sticky(attrs[:sticky])

            define_singleton_method(:call) do |**params|
              symbol_inputs.each do |name|
                params[name] = params[name].to_sym if params[name].is_a?(String)
              end
              if runner_ref.respond_to?(func_ref)
                result = runner_ref.public_send(func_ref, **params)
                response = text_response(result)
                response[:error] = true if Legion::MCP::ToolResult.failed?(result: result)
                response
              else
                error_response("function #{func_ref} not found on #{runner_ref}")
              end
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: true, operation: :"discovery_call_#{func_ref}")
              error_response(e.message)
            end
          end
        end

        def register_in_settings_extensions(tool_class, ext, runner_mod, **options)
          return unless defined?(Legion::Settings::Extensions) &&
                        Legion::Settings::Extensions.respond_to?(:register_tool)

          ext_name = derive_extension_name(ext)
          # Canonical key: the exact gem name (lex-llm-plexus, lex-foo_bar),
          # not the underscore-joined lex_name. Falls back to the legacy form
          # when the module cannot be mapped to a namespace under Extensions.
          gem_name = extension_gem_name(ext)
          Legion::Settings::Extensions.register_tool(tool_class.tool_name, {
                                                       description:   tool_class.respond_to?(:description) ? tool_class.description : nil,
                                                       input_schema:  tool_class.respond_to?(:input_schema) ? tool_class.input_schema : {},
                                                       tool_class:    tool_class,
                                                       dispatch_type: :class_call,
                                                       extension:     options[:owner] || gem_name || "lex-#{ext_name}",
                                                       runner:        derive_runner_snake(runner_mod),
                                                       source:        :tools_discovery,
                                                       deferred:      options[:deferred],
                                                       trigger_words: tool_class.respond_to?(:trigger_words) ? tool_class.trigger_words : [],
                                                       sticky:        tool_class.respond_to?(:sticky?) ? tool_class.sticky? : true,
                                                       mcp_tier:      tool_class.respond_to?(:mcp_tier) ? tool_class.mcp_tier : nil
                                                     })
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: :register_in_settings_extensions)
        end

        def record_tool_owner(ext, tool_class, owner: nil)
          return unless defined?(Legion::Extensions) && Legion::Extensions.respond_to?(:record_extension_resource)

          # Key against the real owner gem so submodule tools attach to the
          # gem's handle instead of minting a phantom handle per submodule.
          gem_name = extension_gem_name(ext) || "lex-#{derive_extension_name(ext).tr('_', '-')}"
          Legion::Extensions.record_extension_resource(owner || gem_name, :tools, tool_class.tool_name)
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: :record_tool_owner)
        end

        def merge_trigger_words(ext, runner_mod)
          ext_words = ext.respond_to?(:trigger_words) ? Array(ext.trigger_words) : []

          # Prefer explicit trigger_words on the runner module itself.
          # Fall back to the runner entry stored by builders/runners.rb, which
          # defaults to [runner_name] when the module doesn't define them.
          runner_words = if runner_mod.respond_to?(:trigger_words) && runner_mod.trigger_words.any?
                           Array(runner_mod.trigger_words)
                         elsif ext.respond_to?(:runners) && ext.runners.is_a?(Hash)
                           entry = ext.runners.values.find { |r| r[:runner_module] == runner_mod }
                           Array(entry&.dig(:trigger_words))
                         else
                           []
                         end

          (ext_words + runner_words).uniq
        end

        def derive_runner_snake(runner_mod)
          mod_name = runner_mod.name
          return 'unknown' unless mod_name

          last = mod_name.split('::').last
          last.gsub(/([A-Z])/, '_\1').sub(/^_/, '').downcase
        end

        def normalize_schema(schema)
          result = (schema || {}).dup
          result[:type] = 'object' unless result.key?(:type) || result.key?('type')
          result[:properties] = {} unless result.key?(:properties) || result.key?('properties')
          result
        end

        def schema_from_definition_inputs(inputs)
          return normalize_schema(inputs) if definition_schema_envelope?(inputs: inputs)

          required = []
          properties = inputs.to_h do |name, descriptor|
            raise ArgumentError, "definition input #{name} must be a Hash" unless descriptor.is_a?(Hash)

            property = descriptor.dup
            flag = property.key?(:required) ? property[:required] : property['required']
            required << name.to_s if flag == true
            if [true, false].include?(flag)
              property.delete(:required)
              property.delete('required')
            end
            %i[type].each do |key|
              key = key.to_s if property.key?(key.to_s)
              next unless property.key?(key)

              types = property[key]
              property[key] = types.is_a?(Array) ? types.map { |type| definition_json_type(type: type) }.uniq : definition_json_type(type: types)
            end
            [name.to_s, property]
          end
          schema = { type: 'object', properties: properties }
          schema[:required] = required unless required.empty?
          schema
        end

        def definition_json_type(type:)
          { 'hash' => 'object', 'symbol' => 'string', 'float' => 'number', 'numeric' => 'number' }.fetch(type.to_s, type.to_s)
        end

        def definition_symbol_inputs(definition:)
          inputs = definition&.[](:inputs)
          return [] unless inputs.is_a?(Hash) && !inputs.empty? && !definition_schema_envelope?(inputs: inputs)

          inputs.filter_map do |name, descriptor|
            types = descriptor[:type] || descriptor['type']
            types = [types] unless types.is_a?(Array)
            name.to_sym if !types.empty? && types.all? { |type| [:symbol, 'symbol'].include?(type) }
          end.freeze
        end

        def definition_schema_envelope?(inputs:)
          type = inputs[:type] || inputs['type']
          required = inputs[:required] || inputs['required']
          properties = inputs[:properties] || inputs['properties']
          return true if type.is_a?(String) || type.is_a?(Symbol) || type.is_a?(Array) || required.is_a?(Array)
          return true if (inputs[:$schema] || inputs['$schema']).is_a?(String)

          properties.is_a?(Hash) && properties.values.all? { |property| property.is_a?(Hash) || property == true || property == false }
        end

        # Canonical gem name for a loaded extension module. Prefers the
        # packaged owner gem (Agentic::Affect::Mood -> lex-agentic-affect,
        # Llm::Plexus -> lex-llm-plexus) so submodule tools key against a real
        # gem and its handle; falls back to the namespace-derived name
        # (lex-foo_bar for FooBar) when no packaged gem owns the namespace.
        def extension_gem_name(ext)
          return nil unless ext.name && defined?(Legion::Extensions) &&
                            Legion::Extensions.respond_to?(:module_lex_name, true)

          owner = (Legion::Extensions.send(:owner_lex_name, ext) if Legion::Extensions.respond_to?(:owner_lex_name, true))
          owner || Legion::Extensions.send(:module_lex_name, ext)
        rescue StandardError
          nil
        end

        def derive_extension_name(ext)
          if ext.respond_to?(:lex_name)
            ext.lex_name.delete_prefix('lex-').tr('-', '_')
          else
            mod_name = ext.name
            return 'unknown' unless mod_name

            last = mod_name.split('::').last
            last.gsub(/([A-Z])/, '_\1').sub(/^_/, '').downcase
          end
        end
      end
    end
  end
end
