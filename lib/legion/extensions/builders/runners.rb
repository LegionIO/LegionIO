# frozen_string_literal: true

require_relative 'base'
require_relative '../definitions'
require 'digest'

module Legion
  module Extensions
    module Builder
      module Runners
        include Legion::Extensions::Builder::Base

        attr_reader :runners

        def build_runners
          @runners = {}
          lex_class.const_set('Runners', Module.new) unless lex_class.const_defined?('Runners')
          require_files(runner_files)
          build_runner_list
        end

        def build_runner_list
          runner_files.each do |file|
            runner_name = file.split('/').last.sub('.rb', '')
            runner_class = "#{lex_class}::Runners::#{runner_name.split('_').collect(&:capitalize).join}"
            loaded_runner = Kernel.const_get(runner_class)
            loaded_runner.extend(Legion::Extensions::Definitions) unless loaded_runner.respond_to?(:definition)
            ensure_lex_helpers(loaded_runner, runner_class)
            Legion::Logging.debug "[Runners] registered: #{runner_class}"
            @runners[runner_name.to_sym] = build_runner_entry(runner_name, runner_class, loaded_runner, file)
            populate_runner_methods(runner_name, loaded_runner)
          end
        end

        def build_runner_entry(runner_name, runner_class, loaded_runner, file)
          entry = {
            extension:       lex_class.to_s.downcase,
            extension_name:  extension_name,
            settings_path:   settings_path,
            extension_class: lex_class,
            runner_name:     runner_name,
            runner_class:    runner_class,
            runner_module:   loaded_runner,
            runner_path:     file,
            class_methods:   {}
          }
          entry[:scheduled_tasks] = loaded_runner.scheduled_tasks if loaded_runner.method_defined?(:scheduled_tasks)
          entry[:trigger_words] = if loaded_runner.respond_to?(:trigger_words) && loaded_runner.trigger_words.any?
                                    loaded_runner.trigger_words
                                  else
                                    [runner_name]
                                  end
          entry[:desc] = settings[:runners][runner_name.to_sym][:desc] if settings.key?(:runners) && settings[:runners].key?(runner_name.to_sym)
          entry
        end

        def populate_runner_methods(runner_name, loaded_runner)
          loaded_runner.public_instance_methods(false).each do |runner_method|
            @runners[runner_name.to_sym][:class_methods][runner_method] = {
              args:       loaded_runner.instance_method(runner_method).parameters,
              definition: loaded_runner.definition_for(runner_method),
              source:     operation_source(callable: loaded_runner.instance_method(runner_method))
            }
          end
          loaded_runner.methods(false).each do |runner_method|
            next if %i[scheduled_tasks runner_description].include?(runner_method)

            @runners[runner_name.to_sym][:class_methods][runner_method] = {
              args:       loaded_runner.method(runner_method).parameters,
              definition: loaded_runner.definition_for(runner_method),
              source:     operation_source(callable: loaded_runner.method(runner_method))
            }
          end
        end

        def runner_modules
          return [] unless defined?(@runners) && @runners.is_a?(Hash)

          @runners.values.filter_map { |r| r[:runner_module] }
        end

        def runner_files
          @runner_files ||= find_files('runners')
        end

        private

        def operation_source(callable:)
          path, line = callable.source_location
          return unless path && File.file?(path)

          { path: File.expand_path(path), line: line, digest: Digest::SHA256.file(path).hexdigest }
        end

        def ensure_lex_helpers(runner_module, runner_class)
          return unless Legion::Extensions.const_defined?(:Helpers, false) &&
                        Legion::Extensions::Helpers.const_defined?(:Lex, false)

          lex_mod = Legion::Extensions::Helpers::Lex
          return if runner_module.ancestors.include?(lex_mod)

          runner_module.include(lex_mod)
          Legion::Logging.info "[Runners] auto-included Helpers::Lex into #{runner_class}"
        end
      end
    end
  end
end
