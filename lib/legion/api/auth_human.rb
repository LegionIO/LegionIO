# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging/helper'
require 'net/http'
require 'securerandom'

module Legion
  class API < Sinatra::Base
    module Routes
      module AuthHuman
        extend Legion::Logging::Helper

        def self.registered(app, **)
          register_authorize(app: app)
          register_callback(app: app)
        end

        def self.resolve_entra_settings(**)
          rbac = Legion::Settings[:rbac]
          entra = rbac.is_a?(Hash) ? rbac[:entra] : nil
          return entra if entra.is_a?(Hash)

          {}
        end

        def self.exchange_code(config = nil, value = nil, entra: config, code: value, **)
          raise ArgumentError, 'entra and code are required' if entra.nil? || code.nil?

          uri = URI("https://login.microsoftonline.com/#{entra[:tenant_id]}/oauth2/v2.0/token")
          response = Net::HTTP.post_form(uri, {
                                           'client_id'     => entra[:client_id],
                                           'client_secret' => entra[:client_secret],
                                           'code'          => code,
                                           'redirect_uri'  => entra[:redirect_uri],
                                           'grant_type'    => 'authorization_code'
                                         })

          return nil unless response.is_a?(Net::HTTPSuccess)

          Legion::JSON.load(response.body)
        rescue IOError, SystemCallError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError, Net::ProtocolError, URI::InvalidURIError,
               Legion::JSON::ParseError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'OAuth code exchange failed') do |failure|
            handle_exception(failure, level: :warn, operation: :exchange_code, error_class: failure.error_class)
          end
          nil
        end

        def self.register_authorize(app:, **)
          app.get '/api/auth/authorize' do
            entra = Legion::API::Routes::AuthHuman.resolve_entra_settings
            unless entra[:tenant_id] && entra[:client_id].is_a?(String) && !entra[:client_id].strip.empty?
              log.error 'API GET /api/auth/authorize returned 500: Entra OAuth settings are missing'
              halt 500, json_error('entra_not_configured', 'Entra OAuth settings are missing', status_code: 500)
            end

            state = Legion::Crypt::JWT.issue(
              { nonce: SecureRandom.hex(16), purpose: 'oauth_state' },
              signing_key: Legion::API::Token.signing_key,
              ttl:         300
            )

            query = URI.encode_www_form({
                                          'client_id'     => entra[:client_id],
                                          'redirect_uri'  => entra[:redirect_uri],
                                          'response_type' => 'code',
                                          'scope'         => 'openid profile',
                                          'state'         => state
                                        })

            redirect "https://login.microsoftonline.com/#{entra[:tenant_id]}/oauth2/v2.0/authorize?#{query}"
          end
        end

        def self.register_callback(app:, **)
          app.get '/api/auth/callback' do
            entra = Legion::API::Routes::AuthHuman.resolve_entra_settings
            audience = entra[:client_id]
            unless entra[:tenant_id] && audience.is_a?(String) && audience.match?(/\S/)
              log.error 'API GET /api/auth/callback returned 500: Entra OAuth settings are missing'
              halt 500, json_error('entra_not_configured', 'Entra OAuth settings are missing', status_code: 500)
            end

            if params[:error]
              log.warn 'API GET /api/auth/callback returned 400: OAuth authorization failed'
              halt 400, json_error('oauth_error', 'OAuth authorization failed', status_code: 400)
            end
            unless params[:code]
              log.warn 'API GET /api/auth/callback returned 400: authorization code is required'
              halt 400, json_error('missing_code', 'authorization code is required', status_code: 400)
            end

            unless Legion::API::Routes::AuthHuman.valid_state?(state: params[:state])
              halt 400, json_error('invalid_state', 'CSRF state token is invalid or expired', status_code: 400)
            end

            token_response = Legion::API::Routes::AuthHuman.exchange_code(entra: entra, code: params[:code])
            unless token_response
              log.error 'API GET /api/auth/callback returned 502: Failed to exchange code for tokens'
              halt 502, json_error('token_exchange_failed', 'Failed to exchange code for tokens', status_code: 502)
            end

            id_token = token_response[:id_token]
            unless id_token
              log.error 'API GET /api/auth/callback returned 502: Entra did not return an id_token'
              halt 502, json_error('no_id_token', 'Entra did not return an id_token', status_code: 502)
            end

            jwks_url = "https://login.microsoftonline.com/#{entra[:tenant_id]}/discovery/v2.0/keys"
            issuer = "https://login.microsoftonline.com/#{entra[:tenant_id]}/v2.0"

            begin
              claims = Legion::Crypt::JWT.verify_with_jwks(
                id_token, jwks_url: jwks_url, issuers: [issuer], audience: audience
              )
            rescue Legion::Crypt::JWT::Error => e
              Legion::Exception::PrivateError.isolate(error: e, message: 'Invalid identity token') do |failure|
                handle_exception(failure, level: :warn, operation: :verify_id_token, error_class: failure.error_class)
              end
              halt 401, json_error('invalid_id_token', 'Invalid identity token', status_code: 401)
            end

            # Role mapping is supplied by the optional legion-rbac gem.
            unless defined?(Legion::Rbac::EntraClaimsMapper)
              halt 501, json_error('claims_mapper_not_available', 'EntraClaimsMapper is not loaded', status_code: 501)
            end

            mapped = Legion::Rbac::EntraClaimsMapper.map_claims(
              claims,
              role_map:     entra[:role_map] || Legion::Rbac::EntraClaimsMapper::DEFAULT_ROLE_MAP,
              group_map:    entra[:group_map] || {},
              default_role: entra[:default_role] || 'worker'
            )

            ttl = 28_800
            token = Legion::API::Token.issue_human_token(
              msid: mapped[:sub], name: mapped[:name], roles: mapped[:roles], ttl: ttl,
              tenant_id: entra[:tenant_id], human_verified: Legion::API::Token.direct_human?(claims: claims)
            )

            log.info 'API: human OAuth callback issued token'
            if request.env['HTTP_ACCEPT']&.include?('application/json')
              json_response({
                              access_token: token,
                              token_type:   'Bearer',
                              expires_in:   ttl,
                              roles:        mapped[:roles],
                              name:         mapped[:name]
                            })
            else
              redirect_url = entra[:success_redirect] || '/api/health'
              redirect "#{redirect_url}#access_token=#{token}"
            end
          end
        end

        def self.valid_state?(state:, **)
          return false if state.to_s.empty?

          claims = Legion::Crypt::JWT.verify(state, verification_key: Legion::API::Token.signing_key)
          claims[:purpose] == 'oauth_state' && !claims[:nonce].to_s.empty?
        rescue Legion::Crypt::JWT::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Invalid OAuth state') do |failure|
            handle_exception(failure, level: :warn, operation: :verify_oauth_state, error_class: failure.error_class)
          end
          false
        end

        class << self
          private :register_authorize, :register_callback
        end
      end
    end
  end
end
