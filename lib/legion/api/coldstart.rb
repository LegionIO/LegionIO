# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/identity/request'

module Legion
  class API < Sinatra::Base
    module Routes
      module Coldstart
        extend Legion::Logging::Helper

        # The local operator command fingerprints the file. The running
        # service supplies only the current authenticated relationship.
        def self.registered(app, **)
          app.post '/api/coldstart/ingest' do
            cache_control :private, :no_store
            body = parse_request_body
            revoke = body == { revoke: true }
            unless request.query_string.empty? && (revoke || body == { approved: true })
              halt 422, json_error('invalid_request', 'Request only an approval or a revocation binding', status_code: 422)
            end

            halt 503, json_error('gaia_unavailable', 'GAIA is not started', status_code: 503) unless defined?(Legion::Gaia::Routes) && Legion::Gaia.started?

            identity = Legion::Gaia::Routes.authenticated_identity(env: request.env)
            halt 401, json_error('authentication_required', 'A human principal is required', status_code: 401) unless identity

            principal = Legion::Identity::Request.from_env(request.env)
            project = principal.to_caller_hash.dig(:requested_by, :project)
            owner = Legion::Gaia.partner_scope(identity: identity, allow_paused: revoke)
            scope = Legion::Gaia.bootstrap_scope(identity: identity, project: project, allow_paused: revoke)
            halt 409, json_error('unavailable', 'This operation is unavailable for the current person', status_code: 409) unless owner && scope

            json_response({ agent_id: Legion::Gaia.agent_id, owner: owner, scope: scope })
          end
        end
      end
    end
  end
end
