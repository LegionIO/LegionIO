# frozen_string_literal: true

require 'legion/workflow/loader'
require 'legion/api/chains'

module Legion
  class API < Sinatra::Base
    module Routes
      module Relationships
        def self.registered(app)
          app.get '/api/relationships' do
            require_data!
            json_collection(Legion::Data::Model::Relationship.order(:id))
          end

          app.post '/api/relationships' do
            Legion::Logging.debug "API: POST /api/relationships params=#{params.keys}"
            require_data!
            body = parse_request_body
            result = Legion::Workflow::Loader.new.create_relationship(attributes: body, expected_revision: body.delete(:expected_revision))
            Legion::API::Routes::Chains.require_graph_write!(context: self, result: result)
            record = result.fetch(:record)
            id = record[:id]
            Legion::Logging.info "API: created relationship #{id}"
            json_response(record, status_code: 201)
          end

          app.get '/api/relationships/:id' do
            require_data!
            record = find_or_halt(Legion::Data::Model::Relationship, params[:id])
            json_response(record.values)
          end

          app.put '/api/relationships/:id' do
            Legion::Logging.debug "API: PUT /api/relationships/#{params[:id]} params=#{params.keys}"
            require_data!
            body = parse_request_body
            result = Legion::Workflow::Loader.new.update_relationship(relationship_id: params[:id].to_i, attributes: body,
                                                                      expected_revision: body.delete(:expected_revision))
            Legion::API::Routes::Chains.require_graph_write!(context: self, result: result)
            Legion::Logging.info "API: updated relationship #{params[:id]}"
            json_response(result.fetch(:record))
          end

          app.delete '/api/relationships/:id' do
            require_data!
            result = Legion::Workflow::Loader.new.delete_relationship(relationship_id:   params[:id].to_i,
                                                                      expected_revision: params[:expected_revision])
            Legion::API::Routes::Chains.require_graph_write!(context: self, result: result)
            Legion::Logging.info "API: deleted relationship #{params[:id]}"
            json_response({ deleted: true })
          end
        end
      end
    end
  end
end
