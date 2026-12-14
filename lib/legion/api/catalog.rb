# frozen_string_literal: true

module Legion
  class API < Sinatra::Base
    module Routes
      module ExtensionCatalog
        def self.registered(app)
          app.get '/api/catalog' do
            entries = Legion::Extensions::Catalog.all
            runner_manifests = build_catalog_runners_batch(entries.keys)
            entries = entries.map do |name, entry|
              build_catalog_manifest(name, entry, runner_manifests: runner_manifests)
            end
            json_response(entries)
          end

          app.get '/api/catalog/:name' do
            name = params[:name]
            entry = Legion::Extensions::Catalog.entry(name)
            unless entry
              halt 404, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { code: 'not_found', message: "Extension #{name} not found" } })
            end

            json_response(build_catalog_manifest(name, entry, runner_manifests: build_catalog_runners_batch([name])))
          end
        end
      end
    end

    helpers do
      def build_catalog_manifest(name, entry, runner_manifests: nil)
        {
          name:          name,
          state:         entry[:state].to_s,
          started_at:    entry[:started_at]&.iso8601,
          permissions:   build_catalog_permissions(name),
          runners:       build_catalog_runners(name, runner_manifests: runner_manifests),
          known_intents: build_catalog_known_intents(name)
        }
      end

      def build_catalog_permissions(name)
        declared = Legion::Extensions::Permissions.declared_paths(name)
        {
          sandbox:     Legion::Extensions::Permissions.sandbox_path(name),
          read_paths:  declared[:read_paths],
          write_paths: declared[:write_paths]
        }
      rescue StandardError => e
        Legion::Logging.warn "API#build_catalog_permissions failed for #{name}: #{e.message}" if defined?(Legion::Logging)
        { sandbox: Legion::Extensions::Permissions.sandbox_path(name), read_paths: [], write_paths: [] }
      end

      def build_catalog_runners(name, runner_manifests: nil)
        manifests = runner_manifests || build_catalog_runners_batch([name])
        manifests.fetch(name, {})
      end

      def build_catalog_runners_batch(names)
        names = names.compact.uniq
        return {} if names.empty?

        runtime = Legion::Extensions.runner_manifests(names: names)
        runners = runtime.each_with_object({}) do |(extension_name, manifest), result|
          result[extension_name] = format_catalog_runners(manifest)
        end
        missing = names - runners.keys
        return runners if missing.empty?

        runners.merge(build_persisted_catalog_runners(missing))
      rescue StandardError => e
        Legion::Logging.warn "API#build_catalog_runners_batch failed: #{e.message}" if defined?(Legion::Logging)
        runners || {}
      end

      def build_persisted_catalog_runners(names)
        return {} unless defined?(Legion::Data) && Legion::Data.respond_to?(:connected?) && Legion::Data.connected?

        extensions = Legion::Data::Model::Extension.where(name: names).eager(runners: :functions).all
        extensions.to_h do |extension|
          [extension.values[:name], extension.runners.each_with_object({}) do |runner, runners|
            values = runner.values
            runners[values[:name]] = {
              methods:     runner.functions.map { |function| function.values[:name] },
              description: values[:description]
            }
          end]
        end
      end

      def format_catalog_runners(manifest)
        manifest.each_with_object({}) do |(runner_name, runner), result|
          next unless runner.is_a?(Hash)

          methods = runner[:class_methods] || runner['class_methods'] || {}
          result[runner_name.to_s] = {
            methods:     methods.keys.map(&:to_s),
            description: runner[:description] || runner['description'] || runner[:desc] || runner['desc']
          }
        end
      end

      def build_catalog_known_intents(name)
        return [] unless defined?(Legion::MCP::PatternStore)

        matched = Legion::MCP::PatternStore.patterns.select do |_hash, pattern|
          pattern[:tool_chain]&.any? { |t| t.start_with?(name) }
        end
        matched.map do |_hash, pattern|
          { intent: pattern[:intent_text], tool_chain: pattern[:tool_chain], confidence: pattern[:confidence] }
        end
      rescue StandardError => e
        Legion::Logging.warn "API#build_catalog_known_intents failed for #{name}: #{e.message}" if defined?(Legion::Logging)
        []
      end
    end
  end
end
