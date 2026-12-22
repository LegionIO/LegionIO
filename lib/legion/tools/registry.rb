# frozen_string_literal: true

require 'legion/settings/extensions'

module Legion
  module Tools
    module Registry
      @always   = []
      @deferred = []
      @mutex    = Mutex.new

      class << self
        def register(tool_class)
          name = tool_class.tool_name
          is_deferred = tool_class.respond_to?(:deferred?) && tool_class.deferred?
          bucket = is_deferred ? :deferred : :always

          @mutex.synchronize do
            target = bucket == :deferred ? @deferred : @always
            other  = bucket == :deferred ? @always : @deferred

            if target.any? { |t| t.tool_name == name } || other.any? { |t| t.tool_name == name }
              Legion::Logging.warn(
                "[Tools::Registry] duplicate registration rejected: #{name} " \
                "(attempted by #{tool_class.name || tool_class.inspect})"
              )
              return false
            end

            target << tool_class
            true
          end
        end

        def tools
          @mutex.synchronize { @always.dup }
        end

        def deferred_tools
          @mutex.synchronize { @deferred.dup }
        end

        def all_tools
          @mutex.synchronize { @always.dup + @deferred.dup }
        end

        def find(name)
          @mutex.synchronize do
            @always.find { |t| t.tool_name == name } ||
              @deferred.find { |t| t.tool_name == name }
          end
        end

        def always_loaded_names
          tools.map(&:tool_name)
        end

        def for_extension(ext_name)
          normalized = normalize_extension(ext_name)
          all_tools.select { |t| t.respond_to?(:extension) && normalize_extension(t.extension) == normalized }
        end

        def for_runner(runner_name)
          all_tools.select { |t| t.respond_to?(:runner) && t.runner == runner_name }
        end

        def tagged(tag)
          all_tools.select { |t| t.respond_to?(:tags) && t.tags.include?(tag) }
        end

        # Retire discovery-owned entries before a new scan. An allowed
        # replacement can then claim the same public name as a retired owner.
        def clear_discovered(**)
          @mutex.synchronize { remove_discovered }
        end

        def clear
          @mutex.synchronize do
            remove_discovered
            @always.clear
            @deferred.clear
          end
        end

        def unregister_extension(ext_name)
          normalized = normalize_extension(ext_name)
          @mutex.synchronize do
            before = @always.size + @deferred.size
            remove_discovered(extension: normalized)
            @always.reject! { |t| t.respond_to?(:extension) && normalize_extension(t.extension) == normalized }
            @deferred.reject! { |t| t.respond_to?(:extension) && normalize_extension(t.extension) == normalized }
            before - (@always.size + @deferred.size)
          end
        end

        private

        def remove_discovered(extension: nil, **)
          retired = {}
          Legion::Settings::Extensions.tools.each do |entry|
            next unless entry[:source] == :tools_discovery
            next if extension && normalize_extension(entry[:extension]) != extension

            Legion::Settings::Extensions.unregister_tool(entry[:name])
            retired[entry[:tool_class]] = entry
          end
          return if retired.empty?

          @always.reject! { |tool| retired.key?(tool) }
          @deferred.reject! { |tool| retired.key?(tool) }

          # The standalone tool registry has no runtime extension handles.
          return unless defined?(Legion::Extensions) && Legion::Extensions.respond_to?(:extension_handle)

          retired.values.group_by { |entry| entry[:extension] }.each do |owner, entries|
            handle = Legion::Extensions.extension_handle(owner)
            next unless handle

            names = entries.map { |entry| entry[:name] }
            Legion::Extensions.update_extension_handle(owner, tools: handle.tools - names)
          end
        end

        def normalize_extension(ext_name)
          ext_name.to_s.delete_prefix('lex-').tr('-', '_')
        end
      end
    end
  end
end
