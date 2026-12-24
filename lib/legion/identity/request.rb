# frozen_string_literal: true

require 'legion/logging/helper'
require 'digest/sha2'
require 'legion/json'

module Legion
  module Identity
    class Request
      include Legion::Logging::Helper
      extend Legion::Logging::Helper

      # Maps middleware-emitted source values to the canonical credential enum.
      # :local is emitted by Middleware#system_principal for unauthenticated loopback
      # requests and must normalize to :system to maintain audit trail consistency.
      # :jwt is intentionally kept distinct — JWT is the transport, not the provider.
      # Entra-specific identification requires issuer inspection (Phase 7 concern).
      SOURCE_NORMALIZATION = {
        api_key:  :api,
        jwt:      :jwt,
        kerberos: :kerberos,
        local:    :system,
        system:   :system
      }.freeze

      PROJECT_NAME = /\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/

      attr_reader :principal_id, :canonical_name, :kind, :groups, :roles, :source, :metadata

      alias id principal_id

      def initialize(principal_id:, canonical_name:, kind:, **attributes)
        @principal_id   = principal_id
        @canonical_name = canonical_name
        @kind           = kind
        @groups         = attributes.fetch(:groups, []).freeze
        @roles          = attributes.fetch(:roles, []).freeze
        source = attributes[:source]
        @source = Legion::Identity::Request::SOURCE_NORMALIZATION.fetch(source&.to_sym, source)
        @metadata = attributes.fetch(:metadata, {}).freeze
        @scope = attributes[:scope]
        @project = attributes[:project]&.dup&.freeze
        freeze
      end

      # Reads the already-resolved identity from the Rack env (set by middleware).
      # Returns nil when the key is absent.
      def self.from_env(env)
        env['legion.principal']
      end

      # Builds a Request from a parsed auth claims hash with symbol keys:
      #   { sub:, name:, preferred_username:, kind:, groups:, resolved_roles:, source: }
      # resolved_roles is the final merged set of Entra app roles + group-derived RBAC
      # roles (populated by Identity::Middleware before calling this method).
      # The source value is normalized via SOURCE_NORMALIZATION at construction time.
      def self.from_auth_context(context = nil, **claims_hash)
        unless context.nil?
          raise ArgumentError, 'pass one claims hash or keyword claims' unless context.is_a?(Hash) && claims_hash.empty?

          claims_hash = context
        end

        raw_name = claims_hash[:name] || claims_hash[:preferred_username] || ''
        stripped = raw_name.to_s.strip.downcase
        stripped = stripped.split('@', 2).first if stripped.include?('@')
        canonical = stripped.gsub('.', '-').gsub(/[^a-z0-9_-]/, '')

        new(
          principal_id:   claims_hash[:sub],
          canonical_name: canonical,
          kind:           claims_hash[:kind] || :human,
          groups:         claims_hash[:groups] || [],
          roles:          Array(claims_hash[:resolved_roles]),
          source:         claims_hash[:source]&.to_sym,
          scope:          claims_hash[:principal_scope]
        )
      end

      def identity_hash
        {
          principal_id:   principal_id,
          canonical_name: canonical_name,
          kind:           kind,
          groups:         groups,
          roles:          roles,
          source:         source
        }
      end

      # Maps to RBAC principal format.
      # :service workers are represented as :worker in RBAC.
      def to_rbac_principal
        {
          identity: canonical_name,
          type:     kind == :service ? :worker : kind
        }
      end

      # Resolve the alias against the issuer-scoped human key used by GAIA.
      def for_project(name:, bindings:, **)
        return unless kind == :human && bindings.is_a?(Array)
        return unless name.is_a?(String) && name.ascii_only? && Legion::Identity::Request::PROJECT_NAME.match?(name)

        owner = to_caller_hash.dig(:requested_by, :principal_id)
        return unless owner

        matches = bindings.select { |item| item.is_a?(Hash) && item[:name] == name && item[:principal_id] == owner }
        return unless matches.one?

        project = matches.first[:project]
        return unless project.is_a?(String) && project.valid_encoding? && project.bytesize.between?(1, 512)
        return unless project.encoding == Encoding::UTF_8 || project.ascii_only?
        return if project.strip.empty? || %w[anonymous default unknown].include?(project.strip.downcase)

        # Never attach a project to the cached process principal.
        Legion::Identity::Request.new(principal_id:, canonical_name:, kind:, groups:, roles:, source:,
                                      metadata:, scope: @scope, project:)
      end

      # Pipeline-compatible caller hash (matches legion-llm pipeline format).
      def to_caller_hash(**)
        requested_by = { id: principal_id, identity: canonical_name, type: kind, credential: source }
        if kind == :human && !principal_id.to_s.strip.empty?
          # Keep the existing issuer-scoped key for previously saved login histories.
          requested_by[:principal_id] = @scope ? "human:#{Digest::SHA256.hexdigest(Legion::JSON.dump(@scope))}" : principal_id
        end
        requested_by[:project] = @project if @project && requested_by[:principal_id]
        { requested_by: requested_by }
      end
    end
  end
end
