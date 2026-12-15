# frozen_string_literal: true

require 'concurrent'

module Legion
  module Identity
    module Broker
      GROUPS_CACHE_TTL = 60
      AUDIT_QUEUE_MAX = 1000
      AUDIT_DROP_LOG_INTERVAL = 100

      class << self
        include Legion::Logging::Helper

        def token_for(provider_name, qualifier: nil, for_context: nil, purpose: nil, context: nil)
          name = provider_name.to_sym
          resolved = resolve_qualifier(name, qualifier: qualifier, for_context: for_context)
          lease = lease_for(name, qualifier: resolved)
          token = lease&.valid? ? lease.token : nil
          emit_audit(provider: name, qualifier: resolved, purpose: purpose, context: context, granted: !token.nil?)
          token
        end

        def credential_for(provider_name, qualifier: nil, for_context: nil, purpose: nil, context: nil)
          token_for(provider_name, qualifier: qualifier, for_context: for_context, purpose: purpose, context: context)
        end

        def lease_for(provider_name, qualifier: nil)
          name = provider_name.to_sym
          resolved = qualifier || default_qualifier_for(name)
          key = [name, resolved].freeze

          renewer = renewers[key]
          return renewer.current_lease if renewer

          static_ref = static_leases[key]
          static_ref&.get
        end

        def renewer_for(provider_name, qualifier: nil)
          name = provider_name.to_sym
          resolved = qualifier || default_qualifier_for(name)
          renewers[[name, resolved].freeze]
        end

        def credentials_for(provider_name, qualifier: nil, service: nil)
          name = provider_name.to_sym
          resolved = qualifier || default_qualifier_for(name)
          lease = lease_for(name, qualifier: resolved)
          return nil unless lease&.valid?

          { token: lease.token, provider: name, service: service, lease: lease }
        end

        def register_provider(provider_name, provider:, lease:, qualifier: :default, default: false)
          name = provider_name.to_sym
          qual = qualifier
          key = [name, qual].freeze

          # Set default qualifier: first registration or explicit default: true
          default_qualifiers[name] = qual if default || !default_qualifiers.key?(name)

          # Store provider instance (first-write-wins per provider name)
          provider_instances[name] ||= provider

          # Stop existing renewer for this specific tuple key
          renewers[key]&.stop!

          if lease&.expires_at.nil? && !lease&.renewable
            # Static credential — store without a background renewal thread
            renewers.delete(key)
            static_leases[key] = Concurrent::AtomicReference.new(lease)
          else
            # Dynamic credential — create LeaseRenewer
            static_leases.delete(key)
            renewers[key] = LeaseRenewer.new(
              provider_name: name,
              provider:      provider,
              lease:         lease
            )
          end
        end

        def refresh_credential(provider_name, qualifier: nil)
          name = provider_name.to_sym
          resolved = qualifier || default_qualifier_for(name)
          key = [name, resolved].freeze

          ref = static_leases[key]
          return false unless ref

          provider = provider_instances[name]
          return false unless provider.respond_to?(:provide_token)

          new_lease = provider.provide_token
          return false unless new_lease&.valid?

          ref.set(new_lease)
          true
        end

        def authenticated?
          Identity::Process.resolved?
        end

        def groups
          owner = false
          flight = cache = nil
          @groups_mutex.synchronize do
            cache = @groups_cache
            cached = cache.get
            return cached[:groups] if cached && (Time.now - cached[:fetched_at]) < GROUPS_CACHE_TTL

            if @groups_fetch
              return cached[:groups] if cached
              # The fetching thread cannot wait for itself; use the existing no-cache fallback.
              return [] if @groups_fetch[:owner] == Thread.current

              flight = @groups_fetch
            else
              owner = true
              flight = @groups_fetch = { owner: Thread.current, result: Concurrent::IVar.new }
            end
          end
          return flight[:result].value! unless owner

          error = nil
          fetched = nil
          begin
            fetched = fetch_groups
            cache.set({ groups: fetched, fetched_at: Time.now })
            fetched
          rescue StandardError => e
            error = e
            raise
          ensure
            @groups_mutex.synchronize do
              if error
                flight[:result].fail(error)
              else
                flight[:result].set(fetched)
              end
              @groups_fetch = nil if @groups_fetch.equal?(flight)
            end
          end
        end

        def invalidate_groups_cache!
          @groups_cache.set(nil)
        end

        def emails
          process_state = Identity::Process.identity_hash
          metadata = process_state[:metadata] || {}
          Array(metadata[:emails])
        end

        def providers
          all_keys = (renewers.keys + static_leases.keys)
          all_keys.map(&:first).uniq
        end

        def credentials_available(provider_name)
          name = provider_name.to_sym
          all_keys = (renewers.keys + static_leases.keys)
          all_keys.select { |k| k.first == name }.map(&:last).uniq
        end

        def leases
          result = {}
          renewers.each do |key, renewer|
            provider_name, qualifier = key
            result[provider_name] ||= {}
            result[provider_name][qualifier] = renewer.current_lease&.to_h
          end
          static_leases.each do |key, ref|
            provider_name, qualifier = key
            result[provider_name] ||= {}
            result[provider_name][qualifier] = ref.get&.to_h unless result[provider_name].key?(qualifier)
          end
          result
        end

        def shutdown
          renewers.each_value do |r|
            r.stop!
          rescue ::Exception => e # rubocop:disable Lint/RescueException
            handle_exception(e, level: :warn, operation: 'identity.broker.shutdown')
          end
          renewers.clear
          static_leases.clear
          provider_instances.clear
          default_qualifiers.clear
          stop_audit_drainer
        end

        def reset!
          shutdown
          @groups_mutex.synchronize do
            @groups_cache = Concurrent::AtomicReference.new(nil)
            @groups_fetch = nil
          end
          @audit_queue = Concurrent::Array.new
          @audit_drops = Concurrent::AtomicFixnum.new(0)
          @audit_drainer = nil
          @audit_drainer_started = Concurrent::AtomicBoolean.new(false)
        end

        private

        def resolve_qualifier(provider_name, qualifier: nil, for_context: nil)
          return qualifier if qualifier

          if for_context
            provider = provider_instances[provider_name]
            if provider.respond_to?(:resolve_qualifier)
              resolved = provider.resolve_qualifier(for_context)
              return resolved if resolved
            end
          end

          default_qualifier_for(provider_name)
        end

        def default_qualifier_for(provider_name)
          default_qualifiers[provider_name] || :default
        end

        def renewers
          @renewers ||= Concurrent::Hash.new
        end

        def static_leases
          @static_leases ||= Concurrent::Hash.new
        end

        def provider_instances
          @provider_instances ||= Concurrent::Hash.new
        end

        def default_qualifiers
          @default_qualifiers ||= Concurrent::Hash.new
        end

        def audit_queue
          @audit_queue ||= Concurrent::Array.new
        end

        def emit_audit(provider:, qualifier:, purpose:, context:, granted:)
          ensure_audit_drainer_started
          event = {
            provider:  provider,
            qualifier: qualifier,
            purpose:   purpose,
            context:   context,
            granted:   granted,
            timestamp: Time.now
          }

          if audit_queue.size >= AUDIT_QUEUE_MAX
            drops = (@audit_drops ||= Concurrent::AtomicFixnum.new(0)).increment
            log.warn("Audit queue full, dropping event (total drops: #{drops})") if (drops % AUDIT_DROP_LOG_INTERVAL).zero?
          else
            audit_queue.push(event)
          end
        end

        def ensure_audit_drainer_started
          # Intentionally a no-op until publish_audit_event has a real
          # implementation. Starting a drainer before a durable sink exists
          # causes queued audit events to be silently discarded.
          @ensure_audit_drainer_started ||= Concurrent::AtomicBoolean.new(false)
        end

        def stop_audit_drainer
          # No background drainer is started until publish_audit_event has a
          # real implementation. Keep this method for API compatibility.
          @audit_drainer = nil
          @audit_drainer_started = Concurrent::AtomicBoolean.new(false)
        end

        def publish_audit_event(event)
          # Future: publish to transport / log store.
          # Until then, events remain in the queue for inspection and are not
          # drained by a background thread.
          event
        end

        def fetch_groups
          process_groups = Identity::Process.identity_hash[:groups]
          return process_groups if process_groups && !process_groups.empty?

          return db_groups if db_available?

          []
        end

        def db_groups
          return [] unless defined?(Legion::Data) && Legion::Data.respond_to?(:connected?) && Legion::Data.connected?

          model = begin
            Legion::Data::Model::Identity::GroupMembership
          rescue StandardError
            nil
          end
          return [] unless model

          principal_id = Identity::Process.id
          memberships = model.where(principal_id: principal_id, status: 'active').all
          memberships.filter_map do |m|
            m.group.name
          rescue StandardError
            nil
          end
        rescue StandardError => e
          log.warn("Broker.db_groups failed: #{e.message}")
          []
        end

        def db_available?
          defined?(Legion::Data) &&
            Legion::Data.respond_to?(:connected?) &&
            Legion::Data.connected?
        end
      end

      # Initialize atomics at module definition time
      @groups_cache = Concurrent::AtomicReference.new(nil)
      @groups_mutex = Mutex.new
      @groups_fetch = nil
      @audit_queue = Concurrent::Array.new
      @audit_drops = Concurrent::AtomicFixnum.new(0)
      @audit_drainer = nil
      @audit_drainer_started = Concurrent::AtomicBoolean.new(false)
    end
  end
end
