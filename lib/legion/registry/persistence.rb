# frozen_string_literal: true

require 'legion/data'
require 'legion/logging/helper'

module Legion
  module Registry
    module Persistence
      class << self
        include Legion::Logging::Helper

        def data_available?(**)
          Legion::Data::Models.loaded_models.to_a.include?('extension_registry') && Legion::Data.connected?
        end

        def load_from_db(**)
          return 0 unless data_available?

          count = 0
          Legion::Data::Model::ExtensionRegistry.all.each do |row|
            entry = Legion::Registry::Entry.new(
              name:        row[:name],
              version:     row[:version],
              author:      row[:author],
              description: row[:description],
              status:      row[:status]&.to_sym,
              airb_status: row[:airb_status],
              risk_tier:   row[:risk_tier]
            )
            Legion::Registry.register(entry, restored: true)
            count += 1
          end
          count
        end

        # Hosts through 1.9.52 pass the entry positionally.
        def persist(legacy_entry = nil, entry: legacy_entry, **)
          raise ArgumentError, 'entry is required' if entry.nil?
          raise ArgumentError, 'provide the entry only once' if legacy_entry && !legacy_entry.equal?(entry)

          return false unless data_available?

          attrs = persistence_attrs(entry: entry)
          existing = Legion::Data::Model::ExtensionRegistry.where(name: entry.name).first

          if existing
            existing.update(**attrs, updated_at: Time.now)
          else
            Legion::Data::Model::ExtensionRegistry.create(**attrs, created_at: Time.now, updated_at: Time.now)
          end

          true
        rescue Sequel::Error => e
          handle_exception(e, level: :warn, operation: :persist_registry_entry, name: entry.name)
          false
        end

        private

        def persistence_attrs(entry:, **)
          parts = entry.name.to_s.split('-')
          mod_name = parts.map(&:capitalize).join('::')

          {
            name:        entry.name,
            module_name: mod_name,
            status:      entry.status.to_s,
            description: entry.description
          }
        end
      end
    end
  end
end
