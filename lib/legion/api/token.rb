# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/crypt'

module Legion
  class API < Sinatra::Base
    module Token
      extend Legion::Logging::Helper

      def self.issue_worker_token(worker_id:, owner_msid:, ttl: 3600)
        Legion::Crypt::JWT.issue(
          { worker_id: worker_id, sub: owner_msid, scope: 'worker' },
          signing_key: signing_key,
          ttl:         ttl,
          issuer:      'legion'
        )
      end

      def self.issue_human_token(msid:, name: nil, roles: [], ttl: 28_800, **context)
        claims = { sub: msid, name: name, roles: roles, scope: 'human' }
        claims[:tid] = context[:tenant_id] if context[:tenant_id]
        claims[:human_verified] = false unless context.fetch(:human_verified, true) == true
        Legion::Crypt::JWT.issue(
          claims,
          signing_key: signing_key,
          ttl:         ttl,
          issuer:      'legion'
        )
      end

      def self.direct_human?(claims:, delegated: false, **)
        return false if claims[:idtyp] == 'app' || claims.values_at(:actor, :act, :worker_id, :owner_msid).any?
        return true unless delegated

        # Roles and an object ID alone are also possible on application tokens.
        claims[:scp].is_a?(String) && !claims[:scp].strip.empty?
      end

      def self.signing_key(**)
        key = Legion::Crypt.cluster_secret
        return key unless key.nil? || key.to_s.strip.empty?

        raise 'no signing key available - Legion::Crypt not initialized'
      end
    end
  end
end
