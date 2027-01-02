# frozen_string_literal: true

module Legion
  class API < Sinatra::Base
    module Routes
      module Mesh
        def self.registered(app, **)
          app.get '/api/mesh/status' do
            require_mesh!
            result = Legion::Ingress.run(
              runner_class:  'Legion::Extensions::Mesh::Runners::Mesh',
              function:      'mesh_status',
              source:        :api,
              payload:       {},
              generate_task: false,
              check_subtask: false
            )
            json_response(result)
          rescue StandardError => e
            Legion::Logging.log_exception(e, payload_summary: 'GET /api/mesh/status', component_type: :api)
            json_error('mesh_error', e.message, status_code: 500)
          end

          app.get '/api/mesh/peers' do
            require_mesh!
            result = Legion::Ingress.run(
              runner_class:  'Legion::Extensions::Mesh::Runners::Mesh',
              function:      'find_agents',
              source:        :api,
              payload:       { capability: nil, list: true },
              generate_task: false,
              check_subtask: false
            )
            json_response(result)
          rescue StandardError => e
            Legion::Logging.log_exception(e, payload_summary: 'GET /api/mesh/peers', component_type: :api)
            json_error('mesh_error', e.message, status_code: 500)
          end
        end
      end
    end
  end
end
