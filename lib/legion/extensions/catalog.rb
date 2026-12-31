# frozen_string_literal: true

require 'legion/data/local'
require 'legion/extensions/catalog/registry'
require 'legion/extensions/catalog/available'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Catalog
      STATES = %i[failed registered loaded starting running stopping stopped].freeze
      STATE_ORDER = STATES.each_with_index.to_h.freeze

      @pending_persists_mutex = Mutex.new
      @pending_persists = {}

      class << self
        include Legion::Logging::Helper

        def register(lex_name, state: :registered)
          return if @entries&.key?(lex_name)

          entries[lex_name] = {
            state:         state,
            registered_at: Time.now,
            started_at:    nil,
            stopped_at:    nil
          }
        end

        def transition(lex_name, new_state)
          return unless entries.key?(lex_name)

          entries[lex_name][:state] = new_state
          entries[lex_name][:started_at] = Time.now if new_state == :running
          entries[lex_name][:stopped_at] = Time.now if new_state == :stopped

          publish_transition(lex_name: lex_name, new_state: new_state)
          persist_transition(lex_name: lex_name, new_state: new_state)
        end

        def state(lex_name)
          entries.dig(lex_name, :state)
        end

        def entry(lex_name)
          entries[lex_name]
        end

        def loaded?(lex_name)
          s = state(lex_name)
          return false unless s

          STATE_ORDER[s] >= STATE_ORDER[:loaded]
        end

        def running?(lex_name)
          state(lex_name) == :running
        end

        def all
          entries.dup
        end

        def reset!(**)
          @entries = {}
          @pending_persists_mutex.synchronize { @pending_persists.clear }
        end

        def flush_persisted_transitions(**)
          return unless Legion::Data::Local.connected?

          pending = @pending_persists_mutex.synchronize do
            return if @pending_persists.empty?

            @pending_persists.dup.tap { @pending_persists.clear }
          end

          register_local_migrations!
          require 'legion/data/models/local/extension_catalog'

          catalog = Legion::Data::Model::Local::ExtensionCatalog.on(database: Legion::Data::Local.connection)
          now = Time.now
          catalog.db.transaction do
            pending.each do |lex_name, new_state|
              state = new_state.to_s
              catalog.insert_conflict(target: :lex_name, update: { state: state, updated_at: now },
                                      update_where: Sequel.~(state: state))
                     .insert(lex_name: lex_name, state: state, created_at: now, updated_at: now)
            end
          end
          log.info "Catalog persisted #{pending.size} transitions"
        rescue Sequel::Error, IOError, SystemCallError => e
          # Keep any newer transition that arrived while this batch was writing.
          @pending_persists_mutex.synchronize { @pending_persists = pending.merge(@pending_persists) } if pending
          handle_exception(e, level: :warn, operation: :flush_persisted_transitions)
        end

        def register_local_migrations!(**)
          return if Legion::Data::Local.registered_migrations.key?(:extension_catalog)

          Legion::Data::Local.register_migrations(name: :extension_catalog, path: File.expand_path('../data/local_migrations', __dir__))
        end

        private

        def entries
          @entries ||= {}
        end

        def publish_transition(lex_name:, new_state:, **)
          return unless defined?(Legion::Transport::Connection) &&
                        Legion::Transport::Connection.respond_to?(:session_open?) &&
                        Legion::Transport::Connection.session_open?

          payload = Legion::JSON.dump({
                                        lex_name:  lex_name,
                                        state:     new_state.to_s,
                                        timestamp: Time.now.to_i
                                      })

          catalog_exchange.publish(payload, routing_key: "legion.catalog.#{lex_name}.#{new_state}",
                                            content_type: 'application/json', persistent: true)
        rescue StandardError => e
          @catalog_exchange = nil
          handle_exception(e, level: :warn, operation: :publish_transition, lex_name: lex_name, state: new_state)
        end

        def catalog_exchange
          return @catalog_exchange if @catalog_exchange&.channel&.open?

          @catalog_exchange = Legion::Transport::Exchange.new('legion.catalog')
        end

        def persist_transition(lex_name:, new_state:, **)
          @pending_persists_mutex.synchronize { @pending_persists[lex_name] = new_state }
        end
      end

      register_local_migrations!
    end
  end
end
