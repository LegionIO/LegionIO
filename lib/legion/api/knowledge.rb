# frozen_string_literal: true

require 'legion/identity/request'
require 'legion/runner/outcome'

module Legion
  class API < Sinatra::Base
    module Routes
      module Knowledge
        def self.registered(app)
          register_query_routes(app)
          register_ingest_routes(app)
          register_maintenance_routes(app)
          register_monitor_routes(app)
        end

        def self.register_query_routes(app)
          app.helpers Legion::API::Routes::Knowledge::QueryHelpers

          app.post '/api/knowledge/query' do
            require_knowledge_query!
            body = parse_request_body
            result = Legion::Extensions::Knowledge::Runners::Query.query(
              synthesize: body.fetch(:synthesize, true),
              **knowledge_query_arguments(body: body)
            )
            json_response(result)
          end

          app.post '/api/knowledge/retrieve' do
            require_knowledge_query!
            result = Legion::Extensions::Knowledge::Runners::Query.retrieve(**knowledge_query_arguments(body: parse_request_body))
            json_response(result)
          end
        end

        module QueryHelpers
          include Legion::Logging::Helper

          def knowledge_query_arguments(body:, **)
            arguments = { question: body[:question], top_k: body[:top_k], request_identity: Legion::Identity::Request.from_env(request.env) }
            return arguments unless body.key?(:source_labels)

            # Optional lex-knowledge versions before 0.6.29 silently discard unknown keywords.
            unless defined?(Legion::Extensions::Knowledge::Helpers::CorpusReceipts.labels?)
              halt 503, json_error('source_labels_unavailable', 'Source filtering requires lex-knowledge 0.6.29 or later', status_code: 503)
            end

            labels = body[:source_labels]
            unless Legion::Extensions::Knowledge::Helpers::CorpusReceipts.labels?(values: labels)
              halt 400, json_error('invalid_source_labels', 'source_labels must be a nonempty array of document filenames within the configured limit')
            end

            arguments.merge(source_labels: labels)
          end
        end

        def self.register_ingest_routes(app)
          app.post '/api/knowledge/ingest' do
            require_knowledge_ingest!
            body = parse_request_body

            identity = Legion::Identity::Request.from_env(request.env)
            result = if body[:content]
                       Legion::Extensions::Knowledge::Runners::Ingest.ingest_content(
                         request_identity: identity,
                         content:          body[:content],
                         source_type:      body[:source] || :text,
                         metadata:         { tags: body[:tags] || [] }
                       )
                     elsif body[:path]
                       unless Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: identity)
                         halt 403, json_error('identity_required', 'A matching local source owner is required', status_code: 403)
                       end

                       if File.directory?(body[:path])
                         Legion::Extensions::Knowledge::Runners::Ingest.ingest_corpus(
                           request_identity: identity,
                           path:             body[:path],
                           force:            body[:force] || false,
                           dry_run:          body[:dry_run] || false
                         )
                       else
                         Legion::Extensions::Knowledge::Runners::Ingest.ingest_file(
                           request_identity: identity,
                           file_path:        body[:path],
                           force:            body[:force] || false
                         )
                       end
                     else
                       halt 400, json_error('missing_param', 'content or path is required')
                     end
            json_response(result)
          end

          app.post '/api/knowledge/status' do
            require_knowledge_ingest!
            body = parse_request_body
            ingest = Legion::Extensions::Knowledge::Runners::Ingest
            path = body[:path] ||
                   ingest.settings[:corpus_path] ||
                   Legion::Settings.dig(:knowledge, :default_corpus_path) ||
                   ENV.fetch('LEGION_CORPUS_PATH', nil)

            if path.nil? || path.to_s.empty?
              halt 400, json_error('missing_param',
                                   'path is required when no Knowledge corpus path is configured')
            end

            result = ingest.scan_corpus(path: path, request_identity: Legion::Identity::Request.from_env(request.env))
            json_response(result)
          end
        end

        def self.register_maintenance_routes(app)
          app.post '/api/knowledge/health' do
            require_knowledge_maintenance!
            body = parse_request_body
            result = Legion::Extensions::Knowledge::Runners::Maintenance.health(
              request_identity: Legion::Identity::Request.from_env(request.env),
              path:             body[:path]
            )
            json_response(result)
          end

          app.post '/api/knowledge/maintain' do
            require_knowledge_maintenance!
            body = parse_request_body
            result = Legion::Extensions::Knowledge::Runners::Maintenance.cleanup_orphans(
              request_identity: Legion::Identity::Request.from_env(request.env),
              path:             body[:path],
              dry_run:          body.fetch(:dry_run, true)
            )
            json_response(result)
          end

          app.post '/api/knowledge/quality' do
            require_knowledge_maintenance!
            body = parse_request_body
            result = Legion::Extensions::Knowledge::Runners::Maintenance.quality_report(
              request_identity: Legion::Identity::Request.from_env(request.env),
              limit:            body[:limit]
            )
            json_response(result)
          end
        end

        def self.register_monitor_routes(app)
          monitor_list = lambda do
            require_knowledge_monitor!
            monitors = Legion::Extensions::Knowledge::Runners::Monitor.list_monitors(request_identity: Legion::Identity::Request.from_env(request.env))
            json_response(monitors)
          end

          monitor_add = lambda do
            require_knowledge_monitor!
            body = parse_request_body
            result = Legion::Extensions::Knowledge::Runners::Monitor.add_monitor(
              request_identity: Legion::Identity::Request.from_env(request.env),
              path:             body[:path],
              extensions:       body[:extensions],
              label:            body[:label]
            )
            halt 403, json_error('identity_required', 'A matching local source owner is required', status_code: 403) if result[:error] == 'identity_required'

            json_response(result, status_code: Legion::Runner::Outcome.http_status(result: result, success_status: 201))
          end

          monitor_remove = lambda do
            require_knowledge_monitor!
            body = parse_request_body
            result = Legion::Extensions::Knowledge::Runners::Monitor.remove_monitor(
              request_identity: Legion::Identity::Request.from_env(request.env),
              identifier:       body[:identifier]
            )
            json_response(result)
          end

          # Primary routes
          app.get('/api/knowledge/monitors', &monitor_list)
          app.post('/api/knowledge/monitors', &monitor_add)
          app.delete('/api/knowledge/monitors', &monitor_remove)

          # Interlink v3 aliases
          app.get('/api/extensions/knowledge/runners/monitors/list', &monitor_list)
          app.post('/api/extensions/knowledge/runners/monitors/create', &monitor_add)
          app.delete('/api/extensions/knowledge/runners/monitors/delete', &monitor_remove)

          # Interlink v2 aliases
          app.get('/api/lex/knowledge/monitors', &monitor_list)
          app.post('/api/lex/knowledge/monitors', &monitor_add)
          app.delete('/api/lex/knowledge/monitors', &monitor_remove)

          app.get '/api/knowledge/monitors/status' do
            require_knowledge_monitor!
            result = Legion::Extensions::Knowledge::Runners::Monitor.monitor_status(request_identity: Legion::Identity::Request.from_env(request.env))
            json_response(result)
          end
        end

        class << self
          private :register_query_routes, :register_ingest_routes,
                  :register_maintenance_routes, :register_monitor_routes
        end
      end
    end
  end
end
