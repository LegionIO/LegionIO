# frozen_string_literal: true

require 'legion/workflow/loader'

module Legion
  class API < Sinatra::Base
    module Routes
      module Chains
        def self.registered(app) # rubocop:disable Metrics/AbcSize
          app.get '/api/chains' do
            require_data!
            halt 501, json_error('not_implemented', 'chain data model is not yet available', status_code: 501) unless Legion::Data::Model.const_defined?(:Chain)

            json_collection(Legion::Data::Model::Chain.order(:id))
          end

          app.post '/api/chains' do
            Legion::Logging.debug "API: POST /api/chains params=#{params.keys}"
            require_data!
            unless Legion::Data::Model.const_defined?(:Chain)
              Legion::Logging.warn 'API POST /api/chains returned 501: chain data model is not yet available'
              halt 501, json_error('not_implemented', 'chain data model is not yet available', status_code: 501)
            end

            body = parse_request_body
            unless body[:name]
              Legion::Logging.warn 'API POST /api/chains returned 422: name is required'
              halt 422, json_error('missing_field', 'name is required', status_code: 422)
            end

            result = Legion::Workflow::Loader.new.create_chain(attributes: body, expected_revision: body.delete(:expected_revision))
            Legion::API::Routes::Chains.require_graph_write!(context: self, result: result)
            record = result.fetch(:record)
            id = record[:id]
            Legion::Logging.info "API: created chain #{id} (#{body[:name]})"
            json_response(record, status_code: 201)
          end

          app.get '/api/chains/:id' do
            require_data!
            unless Legion::Data::Model.const_defined?(:Chain)
              Legion::Logging.warn "API GET /api/chains/#{params[:id]} returned 501: chain data model is not yet available"
              halt 501, json_error('not_implemented', 'chain data model is not yet available', status_code: 501)
            end

            record = find_or_halt(Legion::Data::Model::Chain, params[:id])
            json_response(record.values)
          end

          app.put '/api/chains/:id' do
            Legion::Logging.debug "API: PUT /api/chains/#{params[:id]} params=#{params.keys}"
            require_data!
            unless Legion::Data::Model.const_defined?(:Chain)
              Legion::Logging.warn "API PUT /api/chains/#{params[:id]} returned 501: chain data model is not yet available"
              halt 501, json_error('not_implemented', 'chain data model is not yet available', status_code: 501)
            end

            body = parse_request_body
            result = Legion::Workflow::Loader.new.update_chain(chain_id: params[:id].to_i, attributes: body,
                                                               expected_revision: body.delete(:expected_revision))
            Legion::API::Routes::Chains.require_graph_write!(context: self, result: result)
            Legion::Logging.info "API: updated chain #{params[:id]}"
            json_response(result.fetch(:record))
          end

          app.delete '/api/chains/:id' do
            require_data!
            unless Legion::Data::Model.const_defined?(:Chain)
              Legion::Logging.warn "API DELETE /api/chains/#{params[:id]} returned 501: chain data model is not yet available"
              halt 501, json_error('not_implemented', 'chain data model is not yet available', status_code: 501)
            end

            result = Legion::Workflow::Loader.new.delete_chain(chain_id: params[:id].to_i, expected_revision: params[:expected_revision])
            Legion::API::Routes::Chains.require_graph_write!(context: self, result: result)
            Legion::Logging.info "API: deleted chain #{params[:id]}"
            json_response({ deleted: true })
          end
        end

        def self.require_graph_write!(context:, result:)
          return if result[:success]

          status = { not_found: 404, revision_conflict: 409, storage_failure: 503, storage_limitation: 503 }.fetch(result[:error], 422)
          context.halt status, context.json_error(result[:error].to_s, 'Graph update could not be applied', status_code: status)
        end
      end
    end
  end
end
