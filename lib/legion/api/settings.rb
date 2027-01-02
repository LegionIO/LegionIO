# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  class API < Sinatra::Base
    module Routes
      module Settings
        extend Legion::Logging::Helper

        SENSITIVE_KEYS = %i[password secret token key cert private_key api_key approved_sources project_bindings].freeze
        READONLY_SECTIONS = %i[crypt transport identity rbac api].freeze

        def self.registered(app, **)
          app.get '/api/settings' do
            redacted = redact_hash(hash: Legion::Settings.get.to_hash, sensitive_keys: Legion::API::Routes::Settings::SENSITIVE_KEYS)
            json_response(redacted)
          end

          app.get '/api/settings/:key' do
            key = params[:key].to_sym
            settings_hash = Legion::Settings.get.to_hash
            unless settings_hash.key?(key)
              log.warn "API GET /api/settings/#{key} returned 404: setting not found"
              halt 404, json_error('not_found', "setting '#{key}' not found", status_code: 404)
            end

            value = Legion::Settings[key]
            value = redact_hash(hash: value, sensitive_keys: Legion::API::Routes::Settings::SENSITIVE_KEYS) if value.is_a?(Hash)
            json_response({ key: key, value: value })
          end

          app.put '/api/settings/:key' do
            log.debug 'API: PUT /api/settings'
            key = params[:key].to_sym

            if Legion::API::Routes::Settings::READONLY_SECTIONS.include?(key)
              log.warn "API PUT /api/settings/#{key} returned 403: read-only section"
              halt 403, json_error('forbidden', "setting '#{key}' is read-only via API", status_code: 403)
            end

            body = parse_request_body
            unless body.key?(:value)
              log.warn "API PUT /api/settings/#{key} returned 422: value is required"
              halt 422, json_error('missing_field', 'value is required', status_code: 422)
            end

            if key == :extensions && Legion::API::Routes::Settings.replaces_knowledge?(value: body[:value])
              halt 403, json_error('forbidden', 'Knowledge source settings are operator-managed', status_code: 403)
            end

            Legion::Settings.set_prop(key, body[:value])
            log.info "API: updated setting #{key}"
            json_response({ key: key, value: body[:value] })
          end
        end

        # PUT replaces the entire section. Omitting an installed policy
        # would remove it just as surely as submitting a new one.
        def self.replaces_knowledge?(value:, **)
          [Legion::Settings.get.to_hash[:extensions], value].any? do |section|
            section.is_a?(Hash) && (section.key?(:knowledge) || section.key?('knowledge'))
          end
        end
      end
    end
  end
end
