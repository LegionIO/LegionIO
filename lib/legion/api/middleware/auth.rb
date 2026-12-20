# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging/helper'
require 'legion/crypt'
require 'legion/api/middleware/request_logger'

module Legion
  class API < Sinatra::Base
    module Middleware
      class Auth
        include Legion::Logging::Helper

        SKIP_PATHS       = %w[/api/health /api/ready /api/openapi.json /metrics /api/auth/token /api/auth/worker-token
                              /api/auth/authorize /api/auth/callback /api/auth/negotiate].freeze
        # Match a skip path exactly or as a bounded sub-path (segment boundary),
        # NOT as a bare prefix — `/api/healthily_fake` must not match `/api/health`.
        SKIP_PATTERNS    = SKIP_PATHS.map { |p| %r{\A#{Regexp.escape(p)}(?:/|\z)} }.freeze
        AUTH_HEADER      = 'HTTP_AUTHORIZATION'
        BEARER_PATTERN   = /\ABearer\s+(.+)\z/i
        NEGOTIATE_PATTERN = /\ANegotiate\s+(.+)\z/i
        API_KEY_HEADER = 'HTTP_X_API_KEY'

        # Rack passes the app and may supply its options as a positional hash.
        def initialize(app, opts = {}, **overrides)
          opts = opts.merge(overrides)
          @app        = app
          @enabled    = opts.fetch(:enabled, false)
          @signing_key = opts[:signing_key]
          @api_keys = opts[:api_keys].is_a?(Hash) ? opts[:api_keys].transform_keys(&:to_s) : {}
        end

        def call(env, **)
          authenticate(env: env)
        end

        private

        def authenticate(env:)
          return @app.call(env) unless @enabled
          return @app.call(env) if skip_path?(env['PATH_INFO'])

          # The Bot Framework and Legion use the same bearer header. Only
          # the registered, authenticated GAIA route may verify a bot token.
          if teams_webhook?(env: env)
            %w[legion.auth legion.auth_method legion.worker_id legion.owner_msid legion.principal legion.rbac_principal].each do |key|
              env.delete(key)
            end
            return @app.call(env)
          end

          # Try Negotiate/SPNEGO first (Kerberos)
          result = try_negotiate(env)
          return result if result

          path = Legion::API::Middleware::RequestLogger.private_scope(path: env['PATH_INFO']) || env['PATH_INFO']

          # Try Bearer JWT first
          token = extract_token(env)
          if token
            claims = verify_token(token)
            if claims && claims[:purpose] != 'oauth_state'
              env['legion.auth']        = claims
              env['legion.auth_method'] = 'jwt'
              env['legion.worker_id']   = claims[:worker_id]
              env['legion.owner_msid']  = claims[:sub] || claims[:owner_msid]
              return @app.call(env)
            end
            log.warn "API auth failure: invalid or expired JWT token for #{env['REQUEST_METHOD']} #{path}"
            return unauthorized('invalid or expired token')
          end

          # Try API key
          api_key = extract_api_key(env)
          if api_key
            key_meta = verify_api_key(api_key)
            if key_meta
              env['legion.auth']        = key_meta
              env['legion.auth_method'] = 'api_key'
              env['legion.worker_id']   = key_meta[:worker_id]
              env['legion.owner_msid']  = key_meta[:owner_msid]
              return @app.call(env)
            end
            log.warn "API auth failure: invalid API key for #{env['REQUEST_METHOD']} #{path}"
            return unauthorized('invalid API key')
          end

          log.warn "API auth failure: missing Authorization header for #{env['REQUEST_METHOD']} #{path}"
          unauthorized('missing Authorization header')
        end

        def teams_webhook?(env:)
          return false unless env['REQUEST_METHOD'] == 'POST' && env['PATH_INFO'] == '/api/channels/teams/webhook'
          return false if extract_token(env).to_s.strip.empty?

          routes = Legion::API.router.library_routes['gaia']
          return false unless routes&.name == 'Legion::Gaia::Routes' && routes.equal?(Legion::Gaia::Routes)

          Legion::Gaia::Routes.authenticates_teams_webhook? == true
        end

        def try_negotiate(env)
          negotiate_token = extract_negotiate_token(env)
          return nil unless negotiate_token

          negotiate_result = verify_negotiate(negotiate_token)
          unless negotiate_result
            return kerberos_available? ? unauthorized('Kerberos authentication failed') : nil
          end

          env['legion.auth']        = negotiate_result[:claims]
          env['legion.auth_method'] = 'kerberos'
          env['legion.owner_msid']  = negotiate_result[:claims][:sub]
          status, app_headers, body = @app.call(env)
          response_headers = app_headers.dup
          response_headers['WWW-Authenticate'] = "Negotiate #{negotiate_result[:output_token]}" if negotiate_result[:output_token]
          [status, response_headers, body]
        end

        def skip_path?(path)
          SKIP_PATTERNS.any? { |re| re.match?(path) }
        end

        def extract_negotiate_token(env)
          header = env[AUTH_HEADER]
          return nil unless header

          match = header.match(NEGOTIATE_PATTERN)
          match&.captures&.first
        end

        def verify_negotiate(token)
          return nil unless kerberos_available?

          client = Legion::Extensions::Kerberos::Client.new
          auth_result = client.authenticate(token: token)
          return nil unless auth_result[:success]

          claims = Legion::Rbac::KerberosClaimsMapper.map_with_fallback(
            principal: auth_result[:principal],
            groups:    auth_result[:groups] || [],
            role_map:  kerberos_role_map,
            fallback:  kerberos_fallback
          )

          { claims: claims, output_token: auth_result[:output_token] }
        rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
          raise
        rescue StandardError => e
          # A provider may reject a negotiation with its own exception type.
          Legion::Exception::PrivateError.isolate(error: e, message: 'Kerberos verification failed') do |failure|
            handle_exception(failure, level: :warn, operation: :verify_negotiate, error_class: failure.error_class)
          end
          nil
        end

        # Kerberos and RBAC are optional integrations installed together.
        def kerberos_available?
          defined?(Legion::Extensions::Kerberos::Client) &&
            defined?(Legion::Rbac::KerberosClaimsMapper)
        end

        def kerberos_role_map
          Legion::Settings.dig(:kerberos, :role_map) || {}
        rescue StandardError => e
          Legion::Logging.debug "Auth#kerberos_role_map failed: #{e.message}"
          {}
        end

        def kerberos_fallback
          Legion::Settings.dig(:kerberos, :fallback) || :entra
        rescue StandardError => e
          Legion::Logging.debug "Auth#kerberos_fallback failed: #{e.message}"
          :entra
        end

        def extract_api_key(env)
          env[API_KEY_HEADER]
        end

        def verify_api_key(key)
          metadata = @api_keys[key]
          metadata if metadata.is_a?(Hash)
        end

        def extract_token(env)
          header = env[AUTH_HEADER]
          return nil unless header

          match = header.match(BEARER_PATTERN)
          match&.captures&.first
        end

        def verify_token(token)
          key = @signing_key || Legion::Crypt.cluster_secret
          return nil if key.nil? || key.to_s.strip.empty?

          Legion::Crypt::JWT.verify(token, verification_key: key)
        rescue Legion::Crypt::JWT::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Invalid or expired token') do |failure|
            handle_exception(failure, level: :warn, operation: :verify_token, error_class: failure.error_class)
          end
          nil
        end

        def unauthorized(message)
          body = Legion::JSON.dump({ error: { code: 401, message: message }, meta: { timestamp: Time.now.utc.iso8601 } })
          [401, { 'content-type' => 'application/json' }, [body]]
        rescue StandardError => e
          Legion::Logging.warn "Auth#unauthorized JSON serialization failed: #{e.message}"
          [401, { 'content-type' => 'application/json' }, ["{\"error\":{\"code\":401,\"message\":\"#{message}\"}}"]]
        end
      end
    end
  end
end
