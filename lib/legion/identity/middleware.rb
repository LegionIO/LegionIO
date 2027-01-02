# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/settings'
require 'legion/json'
require 'legion/identity/process'
require 'legion/identity/request'

module Legion
  module Identity
    class Middleware
      include Legion::Logging::Helper

      SKIP_PATHS     = %w[/api/health /api/ready /api/openapi.json /metrics].freeze
      LOOPBACK_BINDS = %w[127.0.0.1 ::1 localhost].freeze

      def self.remote_invocable?(**) = false

      def initialize(app, require_auth: false, bind: nil)
        @app          = app
        @require_auth = require_auth
        @bind = bind
      end

      def call(env)
        return @app.call(env) if skip_path?(env['PATH_INFO'])

        # Bridge from existing auth middleware
        auth_claims  = env['legion.auth']
        auth_method  = env['legion.auth_method']

        request = if auth_claims
                    build_request(auth_claims, auth_method)
                  elsif @require_auth
                    # Auth middleware already handled 401 for protected paths;
                    # this is a safety net for any path that slipped through.
                    nil
                  else
                    # No auth required (loopback bind, lite mode, etc.).
                    # Set a system-level principal so audit trails always have an identity.
                    @system_principal = Legion::Identity::Middleware.system_principal(bind: @bind, previous: @system_principal)
                  end

        selector = env['HTTP_X_LEGION_PROJECT']
        unless selector.nil?
          request = request&.for_project(name: selector, bindings: Legion::Settings[:api][:project_bindings])
          unless request
            body = Legion::JSON.dump({ error: { code: 'project_unavailable', message: 'This project is unavailable.' } })
            return [403, { 'content-type' => 'application/json', 'cache-control' => 'no-store' }, [body]]
          end
        end
        env['legion.principal'] = request

        # Bridge to RBAC principal if legion-rbac is loaded.
        # This is a data bridge — set regardless of enforce/audit mode so
        # the RBAC middleware always has a typed principal to evaluate.
        # Guard: require Legion::Rbac.enabled? to confirm the real gem is loaded
        # (not a minimal test stub), and rescue construction errors defensively.
        if request && defined?(Legion::Rbac::Principal) &&
           defined?(Legion::Rbac) && Legion::Rbac.respond_to?(:enabled?) &&
           Legion::Rbac.enabled?
          begin
            env['legion.rbac_principal'] = Legion::Rbac::Principal.new(
              id:    request.principal_id,
              type:  request.kind == :service ? :worker : request.kind,
              roles: request.roles,
              team:  request.metadata&.dig(:team)
            )
          rescue StandardError
            # Best-effort bridge: leave legion.rbac_principal unset on construction errors.
          end
        end

        response = @app.call(env)
        return response unless selector

        status, headers, body = response
        [status, headers.merge('x-legion-project' => selector), body]
      end

      # Returns whether the API should require authentication.
      # Skips auth for lite mode and loopback binds (local dev / CI).
      def self.require_auth?(bind:, mode:)
        return false if mode == :lite
        return false if LOOPBACK_BINDS.include?(bind)

        true
      end

      # Boot and requests must agree on the local identity even if extension
      # discovery upgraded the process identity since the previous request.
      def self.system_principal(bind:, previous: nil, **)
        attrs = system_identity_attributes(bind: bind)
        source = Legion::Identity::Request::SOURCE_NORMALIZATION.fetch(attrs[:source], attrs[:source])
        return previous if previous&.canonical_name == attrs[:canonical_name] && previous.kind == attrs[:kind] && previous.source == source

        Legion::Identity::Request.new(principal_id: "system:#{attrs[:canonical_name]}", **attrs)
      end

      def self.system_identity_attributes(bind:, **)
        canonical = Legion::Identity::Process.canonical_name
        canonical = 'system' if canonical.to_s.strip.empty?
        kind = Legion::Identity::Process.kind || :service
        # Never attribute a shared lite listener's requests to the daemon user.
        kind = :service if bind && !Legion::Identity::Middleware::LOOPBACK_BINDS.include?(bind)
        kind = :service if %w[anonymous system unknown default].include?(canonical.to_s.strip.downcase)

        {
          canonical_name: canonical.to_s,
          kind:           kind,
          source:         Legion::Identity::Process.source || :local
        }
      end
      private_class_method :system_identity_attributes

      private

      def skip_path?(path)
        SKIP_PATHS.any? { |p| path.start_with?(p) }
      end

      def build_request(claims, method)
        # Use worker_id as principal_id when present — worker tokens encode both
        # worker_id and sub=owner_msid, and we want the worker's identity, not the owner's.
        principal_id = claims[:worker_id] || claims[:sub] || claims[:owner_msid]

        # For worker tokens (scope: 'worker' or worker_id present), derive canonical_name
        # from the worker's own identity. Production worker JWTs omit :name and carry
        # sub=owner_msid, so falling back to claims[:sub] would inherit the owner's identity.
        worker_token = claims[:scope] == 'worker' || claims[:worker_id]
        display_name = claims[:name] || (worker_token ? principal_id : claims[:sub])

        # Separate group OIDs/names from Entra app roles — they are NOT equivalent.
        # claims[:groups] = group OIDs/names (for GroupRoleMapper)
        # claims[:roles]  = Entra app roles (pre-assigned at token-exchange time)
        groups = Array(claims[:groups])
        roles  = Array(claims[:roles])

        # The optional legion-rbac plugin supplies group-derived roles, including in audit mode.
        resolved_roles = if defined?(Legion::Rbac::GroupRoleMapper) &&
                            Legion::Rbac.respond_to?(:enabled?) &&
                            Legion::Rbac.enabled?
                           group_roles = Legion::Rbac::GroupRoleMapper.resolve_roles(groups: groups)
                           (roles + group_roles).uniq
                         else
                           roles
                         end

        # Auth has already authenticated the request. Retain existing login
        # namespaces so tenants and Kerberos realms keep separate histories.
        scope = case method.to_s
                when 'jwt'
                  ['jwt', claims[:iss], claims[:tid] || claims[:tenant_id], principal_id]
                when 'kerberos'
                  subject, realm = principal_id.to_s.split('@', 2)
                  ['kerberos', 'kerberos', (realm || claims[:ad_fqdn]).to_s.downcase, subject]
                end

        Legion::Identity::Request.from_auth_context(
          sub: principal_id, name: display_name, kind: determine_kind(claims, method),
          groups: groups, resolved_roles: resolved_roles, source: method&.to_sym, principal_scope: scope
        )
      end

      def determine_kind(claims, method)
        return :service if claims[:scope] == 'worker' || claims[:worker_id] || method == 'api_key'
        return :service if claims[:kind] && claims[:kind].to_s != 'human'
        return :service if claims[:idtyp] == 'app' || claims[:human_verified] == false
        return :service if claims.values_at(:owner_msid, :act, :actor, :purpose).any?

        :human
      end
    end
  end
end
