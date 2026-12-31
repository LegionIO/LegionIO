# frozen_string_literal: true

require 'digest'
require 'sequel'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Workflow
    class Loader
      include Legion::Logging::Helper

      class InvalidGraph < StandardError
        attr_reader :code, :details

        def initialize(code, **details)
          @code = code
          @details = details
          super(code.to_s)
        end
      end

      CONFIG_FIELDS = %i[id chain_id trigger_id action_id name conditions transformation engine delay allow_new_chains active status relationship_type
                         options].freeze
      SCOPE_FIELDS = %i[tenant_id scope scope_kind scope_ref].freeze

      def preview(manifest:, expected_revision: nil, activate: nil, **)
        prepared = prepare_manifest(manifest: manifest)
        graph_transaction(name: manifest.name, mutation: false) do
          plan = reconciliation_plan(manifest: manifest, prepared: prepared, expected_revision: expected_revision, activate: activate, lock: false)
          preview_receipt(plan: plan)
        end
      rescue InvalidGraph => e
        { definition_digest: nil, prior_revision: e.details[:prior_revision], chain_id: nil, relationships: [],
          errors: e.details[:errors] || [e.code.to_s] }.merge(graph_failure(error: e))
      rescue Sequel::DatabaseError => e
        handle_exception(e, level: :warn, operation: :workflow_preview)
        { success: false, error: :storage_failure, definition_digest: nil, prior_revision: nil, chain_id: nil, relationships: [], errors: ['storage_failure'] }
      end

      def install(manifest, expected_revision: nil, activate: nil, **)
        prepared = prepare_manifest(manifest: manifest)
        raise InvalidGraph.new(:invalid_definition, errors: ['activate must be boolean']) unless [nil, true, false].include?(activate)

        graph_transaction(name: manifest.name) do
          plan = reconciliation_plan(manifest: manifest, prepared: prepared, expected_revision: expected_revision, activate: activate)
          chain = plan[:chain]
          if chain.nil?
            raise InvalidGraph.new(:storage_limitation, reason: :absent_name_serialization_unavailable) if chain_database.database_type == :mysql

            id = Legion::Data::Model::Chain.insert(name: manifest.name, active: false)
            chain = Legion::Data::Model::Chain.where(id: id).first
          end
          ids = apply_relationship_plan(chain: chain, plan: plan)
          update_record(model: Legion::Data::Model::Chain, record: chain, values: { active: plan[:active] })
          invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: plan[:previous_ids] + ids)
          invalidate_after_commit(model: Legion::Data::Model::Chain, ids: [chain[:id]])
          stored = stored_graph(chain: Legion::Data::Model::Chain.where(id: chain[:id]).first)
          { success: true, chain_id: chain[:id], relationship_ids: ids, definition_digest: plan[:definition_digest],
            revision: graph_digest(value: stored), active: plan[:active] }
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      rescue Sequel::DatabaseError => e
        handle_exception(e, level: :warn, operation: :workflow_install)
        { success: false, error: :storage_failure }
      end

      def withdraw(name:, expected_revision:, **)
        raise InvalidGraph, :revision_required unless expected_revision.is_a?(String) && !expected_revision.empty?

        graph_transaction(name: name) do
          chain = resolve_chain(name: name)
          raise InvalidGraph, :not_found unless chain

          verify_revision!(chain: chain, expected_revision: expected_revision)
          ids = relationships(chain: chain).map { |row| row[:id] }
          Legion::Data::Model::Relationship.where(chain_id: chain[:id]).update(active: false)
          Legion::Data::Model::Chain.where(id: chain[:id]).update(active: false)
          invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: ids)
          invalidate_after_commit(model: Legion::Data::Model::Chain, ids: [chain[:id]])
          current = Legion::Data::Model::Chain.where(id: chain[:id]).first
          { success: true, chain_id: chain[:id], relationship_ids: relationships(chain: current).map { |row| row[:id] },
            revision: graph_digest(value: stored_graph(chain: current)), active: false }
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      end

      def uninstall(name, expected_revision: nil, chain_id: nil, **)
        graph_transaction(name: name) do
          chain = resolve_chain(name: name, chain_id: chain_id)
          raise InvalidGraph, :not_found unless chain

          verify_revision!(chain: chain, expected_revision: expected_revision)
          ids = relationships(chain: chain).map { |row| row[:id] }
          count = Legion::Data::Model::Relationship.where(chain_id: chain[:id]).delete
          Legion::Data::Model::Chain.where(id: chain[:id]).delete
          invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: ids)
          invalidate_after_commit(model: Legion::Data::Model::Chain, ids: [chain[:id]])
          { success: true, deleted_relationships: count }
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      end

      def list
        Legion::Data::Model::Chain.all.map do |chain|
          v = chain.values
          rel_count = Legion::Data::Model::Relationship.where(chain_id: v[:id]).count
          { id: v[:id], name: v[:name], relationships: rel_count }
        end
      end

      def status(name, chain_id: nil, **)
        graph_transaction(name: name, mutation: false) do
          chain = resolve_chain(name: name, chain_id: chain_id, lock: false)
          raise InvalidGraph, :not_found unless chain

          rels = relationships(chain: chain).map { |row| format_relationship(row) }
          { success: true, name: name, chain_id: chain[:id], relationships: rels, active: chain[:active],
            revision: graph_digest(value: stored_graph(chain: chain)) }
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      end

      def create_chain(attributes:, expected_revision: nil, **)
        mutate_chain(attributes: attributes, expected_revision: expected_revision)
      end

      def update_chain(chain_id:, attributes:, expected_revision: nil, **)
        mutate_chain(chain_id: chain_id, attributes: attributes, expected_revision: expected_revision)
      end

      def delete_chain(chain_id:, expected_revision: nil, **)
        mutate_chain(chain_id: chain_id, expected_revision: expected_revision, remove: true)
      end

      def create_relationship(attributes:, expected_revision: nil, **)
        mutate_relationship(attributes: attributes, expected_revision: expected_revision)
      end

      def update_relationship(relationship_id:, attributes:, expected_revision: nil, **)
        mutate_relationship(relationship_id: relationship_id, attributes: attributes, expected_revision: expected_revision)
      end

      def delete_relationship(relationship_id:, expected_revision: nil, **)
        mutate_relationship(relationship_id: relationship_id, expected_revision: expected_revision, remove: true)
      end

      private

      def mutate_chain(chain_id: nil, attributes: {}, expected_revision: nil, remove: false)
        values = portable_value(value: attributes)
        name = values[:name]
        graph_transaction(name: name) do
          chain = chain_id ? locked_record(model: Legion::Data::Model::Chain, id: chain_id) : nil
          raise InvalidGraph, :not_found if chain_id && !chain
          raise InvalidGraph, :identity_conflict if chain && values[:id] && values[:id] != chain[:id]
          raise InvalidGraph.new(:storage_limitation, reason: :absent_name_serialization_unavailable) if !chain && chain_database.database_type == :mysql

          verify_revision!(chain: chain, expected_revision: expected_revision)
          if remove
            ids = relationships(chain: chain).map { |row| row[:id] }
            Legion::Data::Model::Relationship.where(chain_id: chain[:id]).update(active: false)
            Legion::Data::Model::Chain.where(id: chain[:id]).delete
            invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: ids)
            invalidate_after_commit(model: Legion::Data::Model::Chain, ids: [chain[:id]])
            next({ success: true, deleted: true })
          end
          if chain
            update_record(model: Legion::Data::Model::Chain, record: chain, values: values)
            id = chain[:id]
          else
            id = Legion::Data::Model::Chain.insert(values)
          end
          current = Legion::Data::Model::Chain.where(id: id).first
          if current[:active] == false
            ids = relationships(chain: current).map { |row| row[:id] }
            Legion::Data::Model::Relationship.where(chain_id: id).update(active: false)
            invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: ids)
          end
          invalidate_after_commit(model: Legion::Data::Model::Chain, ids: [id])
          { success: true, record: current.values, revision: graph_digest(value: stored_graph(chain: current)) }
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      rescue Sequel::DatabaseError => e
        handle_exception(e, level: :warn, operation: :workflow_chain_write)
        { success: false, error: :storage_failure }
      end

      def mutate_relationship(relationship_id: nil, attributes: {}, expected_revision: nil, remove: false)
        values = portable_value(value: attributes)
        if values.key?(:engine)
          validate_engine!(engine: values[:engine]) unless values[:engine].nil?
          values[:engine] = values[:engine]&.to_s
        end
        before = relationship_id ? Legion::Data::Model::Relationship.where(id: relationship_id).first : nil
        raise InvalidGraph, :not_found if relationship_id && !before

        graph_transaction do
          row, chain = locked_relationship_scope(relationship_id: relationship_id, before: before, values: values)

          prior = chain ? graph_digest(value: stored_graph(chain: chain)) : (row && graph_digest(value: row.values.except(:created, :updated)))
          raise InvalidGraph.new(:revision_conflict, prior_revision: prior) if expected_revision && expected_revision != prior

          if remove
            Legion::Data::Model::Relationship.where(id: row[:id]).delete
            invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: [row[:id]])
            next({ success: true, deleted: true })
          end
          validate_relationship_update!(values: values, row: row)
          values[:active] = false if chain && !chain[:active]
          if row
            update_record(model: Legion::Data::Model::Relationship, record: row, values: values)
            id = row[:id]
          else
            id = Legion::Data::Model::Relationship.insert(values)
          end
          current = Legion::Data::Model::Relationship.where(id: id).first
          invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: [id])
          revision = chain ? graph_digest(value: stored_graph(chain: chain)) : graph_digest(value: current.values.except(:created, :updated))
          { success: true, record: current.values, revision: revision }
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      rescue Sequel::DatabaseError => e
        handle_exception(e, level: :warn, operation: :workflow_relationship_write)
        { success: false, error: :storage_failure }
      end

      def locked_record(model:, id:)
        dataset = model.where(id: id)
        dataset = dataset.for_update unless chain_database.database_type == :sqlite
        dataset.first
      end

      def locked_relationship_scope(relationship_id:, before:, values:)
        chain_id = before ? before[:chain_id] : values[:chain_id]
        chain = chain_id ? locked_record(model: Legion::Data::Model::Chain, id: chain_id) : nil
        row = relationship_id ? locked_record(model: Legion::Data::Model::Relationship, id: relationship_id) : nil
        raise InvalidGraph, :not_found if relationship_id && !row
        raise InvalidGraph, :revision_conflict if row && row[:chain_id] != chain_id
        raise InvalidGraph, :identity_conflict if row && values[:id] && values[:id] != row[:id]
        raise InvalidGraph, :scope_identity_conflict if row && values.key?(:chain_id) && values[:chain_id] != row[:chain_id]
        raise InvalidGraph, :chain_unavailable if chain_id && !chain

        [row, chain]
      end

      def invalidate_after_commit(model:, ids:)
        return unless model.respond_to?(:cache_delete_pk)

        model.db.after_commit(savepoint: true) { ids.uniq.each { |id| model.cache_delete_pk(id) } }
      end

      def validate_relationship_update!(values:, row:)
        %i[trigger_id action_id].each do |field|
          raise InvalidGraph, :endpoint_identity_conflict if row && values.key?(field) && values[field] != row[field]
          next unless values[field]
          raise InvalidGraph.new(:unresolved_target, field: field) unless Legion::Data::Model::Function.where(id: values[field]).any?
        end
        if values[:delay].is_a?(Numeric) && Legion::Data::Model::Relationship.db_schema.dig(:delay, :type) == :integer && values[:delay] != values[:delay].to_i
          raise InvalidGraph.new(:storage_limitation, reason: :delay_precision_unsupported)
        end

        %i[conditions transformation].each do |field|
          values[field] = rule_value(value: values[field]) if values.key?(field)
        end
        return unless values.key?(:options)

        previous = row && row[:options] ? decoded_options(value: row[:options]) : {}
        requested = values[:options].nil? ? {} : decoded_options(value: values[:options])
        SCOPE_FIELDS.each do |field|
          next unless row
          next if values[:options].is_a?(Hash) && !requested.key?(field)
          next unless previous.key?(field) || requested.key?(field)
          raise InvalidGraph, :scope_identity_conflict unless previous[field] == requested[field]
        end
        values[:options] = Legion::JSON.dump(deep_merge_options(previous: previous, changes: requested))
      end

      def prepare_manifest(manifest:)
        raise InvalidGraph.new(:invalid_definition, errors: manifest.errors) unless manifest.valid?

        missing = check_requirements(manifest.requires)
        raise InvalidGraph.new(:missing_gems, gems: missing) unless missing.empty?

        definition = portable_value(value: manifest.definition)
        manifest.relationships.each do |relationship|
          engine = relationship.key?(:engine) ? relationship[:engine] : definition[:engine]
          validate_engine!(engine: engine) unless engine.nil?
        end
        { definition: definition }
      end

      def chain_database
        unless defined?(Legion::Data::Model::Chain) && defined?(Legion::Data::Model::Relationship) &&
               defined?(Legion::Data::Model::Function) && defined?(Legion::Data::Model::Runner) && defined?(Legion::Data::Model::Extension)
          raise InvalidGraph.new(:storage_limitation, reason: :named_models_unavailable)
        end

        models = [Legion::Data::Model::Chain, Legion::Data::Model::Relationship, Legion::Data::Model::Function,
                  Legion::Data::Model::Runner, Legion::Data::Model::Extension]
        database = models.first.db
        raise InvalidGraph.new(:storage_limitation, reason: :different_model_databases) unless models.all? { |model| model.db.equal?(database) }

        database
      end

      def graph_transaction(name: nil, mutation: true, &)
        database = chain_database
        raise InvalidGraph.new(:storage_limitation, reason: :outer_transaction_isolation_unavailable) if database.in_transaction?

        case database.database_type
        when :sqlite
          database.transaction(mode: mutation ? :immediate : :deferred, savepoint: !mutation, &)
        when :postgres
          database.transaction(isolation: mutation ? :serializable : :repeatable, savepoint: true) do
            if mutation && name
              key = Digest::SHA256.digest("legion.workflow:#{name}").unpack1('q>')
              database.get(Sequel.function(:pg_advisory_xact_lock, key))
            end
            yield
          end
        when :mysql
          database.transaction(isolation: :repeatable, savepoint: true, &)
        else
          raise InvalidGraph.new(:storage_limitation, reason: :unsupported_adapter)
        end
      end

      def resolve_chain(name:, chain_id: nil, lock: true)
        dataset = Legion::Data::Model::Chain.where(name: name)
        dataset = dataset.where(id: chain_id) if chain_id
        dataset = dataset.for_update if lock && chain_database.database_type != :sqlite
        rows = dataset.all
        raise InvalidGraph, :chain_identity_conflict if chain_id && rows.empty?
        raise InvalidGraph, :chain_ambiguous if rows.size > 1

        rows.first
      end

      def relationships(chain:)
        Legion::Data::Model::Relationship.where(chain_id: chain[:id]).order(:id).all
      end

      def stored_graph(chain:)
        return unless chain

        { chain: chain.values.except(:created, :updated), relationships: relationships(chain: chain).map { |row| row.values.except(:created, :updated) } }
      end

      def verify_revision!(chain:, expected_revision:)
        actual = chain ? graph_digest(value: stored_graph(chain: chain)) : nil
        raise InvalidGraph.new(:revision_conflict, prior_revision: actual) if expected_revision && expected_revision != actual

        actual
      end

      def reconciliation_plan(manifest:, prepared:, expected_revision:, activate: nil, lock: true)
        raise InvalidGraph.new(:invalid_definition, errors: ['activate must be boolean']) unless [nil, true, false].include?(activate)

        chain = resolve_chain(name: manifest.name, chain_id: manifest.chain_id, lock: lock)
        prior = verify_revision!(chain: chain, expected_revision: expected_revision || manifest.expected_revision)
        rows = chain ? relationships(chain: chain) : []
        explicit_active = !activate.nil? || !manifest.active.nil?
        active = activate.nil? ? manifest.active : activate
        active = chain ? chain[:active] : true if active.nil?
        scope = prepared[:definition].slice(*SCOPE_FIELDS).compact
        seen = []
        planned = manifest.relationships.each_with_index.map do |relationship, index|
          relationship = relationship.merge(engine: prepared[:definition][:engine]) if !relationship.key?(:engine) && prepared[:definition].key?(:engine)
          defaults = prepared[:definition][:options] || {}
          relationship = relationship.merge(options: deep_merge_options(previous: defaults, changes: relationship[:options] || {}))
          trigger = resolve_endpoint!(reference: relationship[:trigger], kind: :trigger, index: index)
          action = resolve_endpoint!(reference: relationship[:action], kind: :action, index: index)
          row = adopted_relationship(rows: rows, relationship: relationship, trigger: trigger, action: action)
          identity = relationship[:name] || [trigger, action]
          raise InvalidGraph, :relationship_ambiguous if seen.include?(identity)

          seen << identity
          values = relationship_values(relationship: relationship, row: row, scope: scope,
                                       active: active, explicit_active: explicit_active)
          { row: row, values: values.merge(trigger_id: trigger, action_id: action) }
        end
        digest = graph_digest(value: { definition: prepared[:definition].except(:expected_revision), activation: activate,
                                      endpoints: planned.map { |entry| entry[:values].slice(:trigger_id, :action_id) } })
        { chain: chain, prior_revision: prior, previous_ids: rows.map { |row| row[:id] }, relationships: planned, definition_digest: digest, active: active }
      end

      def resolve_endpoint!(reference:, kind:, index:)
        extensions = Legion::Data::Model::Extension.where(name: reference[:extension].to_s).all
        raise InvalidGraph.new(:endpoint_ambiguous, relationship: index) if extensions.size > 1
        raise InvalidGraph.new(:"#{kind}_not_found", relationship: index) if extensions.empty?

        runners = Legion::Data::Model::Runner.where(extension_id: extensions.first[:id], name: reference[:runner].to_s).all
        raise InvalidGraph.new(:endpoint_ambiguous, relationship: index) if runners.size > 1
        raise InvalidGraph.new(:"#{kind}_not_found", relationship: index) if runners.empty?

        functions = Legion::Data::Model::Function.where(runner_id: runners.first[:id], name: reference[:function].to_s).all
        raise InvalidGraph.new(:endpoint_ambiguous, relationship: index) if functions.size > 1
        raise InvalidGraph.new(:"#{kind}_not_found", relationship: index) if functions.empty?

        function = functions.first
        raise InvalidGraph.new(:endpoint_identity_conflict, relationship: index) if reference[:function_id] && reference[:function_id] != function[:id]

        function[:id]
      end

      def adopted_relationship(rows:, relationship:, trigger:, action:)
        matches = if relationship[:relationship_id]
                    rows.select { |row| row[:id] == relationship[:relationship_id] }
                  elsif relationship[:name]
                    rows.select { |row| row[:name] == relationship[:name] }
                  else
                    rows.select { |row| row[:name].nil? && row[:trigger_id] == trigger && row[:action_id] == action }
                  end
        raise InvalidGraph, :relationship_identity_conflict if relationship[:relationship_id] && matches.empty?
        raise InvalidGraph, :relationship_ambiguous if matches.size > 1

        row = matches.first
        raise InvalidGraph, :endpoint_identity_conflict if row && (row[:trigger_id] != trigger || row[:action_id] != action)

        row
      end

      def relationship_values(relationship:, row:, scope:, active:, explicit_active:)
        enabled = relationship[:active]
        enabled = row && !explicit_active ? row[:active] : active if enabled.nil?
        enabled = false unless active
        delay = relationship.fetch(:delay, 0)
        raise InvalidGraph.new(:invalid_definition, reason: :invalid_delay) unless delay.is_a?(Numeric) && delay.real? && delay.finite? && delay >= 0
        if Legion::Data::Model::Relationship.db_schema.dig(:delay, :type) == :integer && delay != delay.to_i
          raise InvalidGraph.new(:storage_limitation, reason: :delay_precision_unsupported)
        end

        values = { name: relationship[:name], conditions: rule_value(value: relationship[:conditions]),
                   transformation: rule_value(value: relationship[:transformation]), delay: delay,
                   allow_new_chains: relationship.fetch(:allow_new_chains, false), active: enabled,
                   status: relationship.fetch(:status, row ? row[:status] : 'active'),
                   relationship_type: relationship.fetch(:relationship_type, row ? row[:relationship_type] : 'chain') }
        engine = relationship[:engine]
        values[:engine] = engine&.to_s if relationship.key?(:engine)
        values[:options] = merged_relationship_options(row: row, supplied: relationship[:options], scope: scope)
        values
      end

      def merged_relationship_options(row:, supplied:, scope:)
        return row&.[](:options) if (supplied.nil? || supplied.empty?) && scope.empty?

        previous = row && row[:options] ? decoded_options(value: row[:options]) : {}
        SCOPE_FIELDS.each do |field|
          raise InvalidGraph, :scope_identity_conflict if scope.key?(field) && supplied&.key?(field) && supplied[field] != scope[field]
        end
        requested = portable_value(value: (supplied || {}).merge(scope))
        SCOPE_FIELDS.each do |field|
          next unless row && requested.key?(field)
          raise InvalidGraph, :scope_identity_conflict unless previous[field] == requested[field]
        end
        Legion::JSON.dump(deep_merge_options(previous: previous, changes: requested))
      end

      def decoded_options(value:)
        result = value.is_a?(String) ? Legion::JSON.load(value) : value
        raise InvalidGraph.new(:invalid_definition, reason: :invalid_existing_options) unless result.is_a?(Hash)

        result
      rescue Legion::JSON::ParseError
        raise InvalidGraph.new(:invalid_definition, reason: :invalid_existing_options)
      end

      def deep_merge_options(previous:, changes:)
        previous.merge(changes) do |_, old, replacement|
          old.is_a?(Hash) && replacement.is_a?(Hash) ? deep_merge_options(previous: old, changes: replacement) : replacement
        end
      end

      def apply_relationship_plan(chain:, plan:)
        ids = plan[:relationships].map do |entry|
          if entry[:row]
            update_record(model: Legion::Data::Model::Relationship, record: entry[:row], values: entry[:values])
            entry[:row][:id]
          else
            Legion::Data::Model::Relationship.insert(**entry[:values], chain_id: chain[:id])
          end
        end
        Legion::Data::Model::Relationship.where(chain_id: chain[:id]).exclude(id: ids).update(active: false)
        ids
      end

      def update_record(model:, record:, values:)
        changes = values.reject { |key, value| record[key] == value }
        model.where(id: record[:id]).update(changes) unless changes.empty?
      end

      def preview_receipt(plan:)
        { success: true, definition_digest: plan[:definition_digest], prior_revision: plan[:prior_revision],
          chain_id: plan[:chain]&.[](:id), relationships: plan[:relationships].map { |entry| entry[:values].merge(relationship_id: entry[:row]&.[](:id)) },
          active: plan[:active], errors: [] }
      end

      def validate_engine!(engine:)
        raise InvalidGraph, :unsupported_engine unless engine.is_a?(String) || engine.is_a?(Symbol)

        if Gem.loaded_specs.key?('lex-transformer')
          begin
            require 'legion/extensions/transformer'
          rescue LoadError
            raise InvalidGraph, :unsupported_engine
          end
        end
        unless Legion::Data::Model::Relationship.columns.include?(:engine) && defined?(Legion::Extensions::Transformer::Engines::Registry)
          raise InvalidGraph, :unsupported_engine
        end

        begin
          Legion::Extensions::Transformer::Engines::Registry.fetch(name: engine)
        rescue Legion::Extensions::Transformer::InvalidTransformation
          raise InvalidGraph, :unsupported_engine
        end
      end

      def rule_value(value:)
        value.is_a?(String) || value.nil? ? value : Legion::JSON.dump(portable_value(value: value))
      end

      def portable_value(value:)
        case value
        when Hash
          raise InvalidGraph.new(:invalid_definition, reason: :ambiguous_field) unless value.keys.map(&:to_s).uniq.size == value.size

          value.to_h { |key, item| [key.is_a?(String) ? key.to_sym : key, portable_value(value: item)] }
        when Array then value.map { |item| portable_value(value: item) }
        when Module
          raise InvalidGraph.new(:invalid_definition, reason: :owner_source_unavailable) unless value.name

          location = value.respond_to?(:resolve_origin) ? value.method(:resolve_origin).source_location : Object.const_source_location(value.name.to_s)
          raise InvalidGraph.new(:invalid_definition, reason: :owner_source_unavailable) unless value.name && location && File.file?(location.first)

          { owner: value.name, source: { digest: Digest::SHA256.file(location.first).hexdigest, line: location.last } }
        when Float
          raise InvalidGraph.new(:invalid_definition, reason: :nonfinite_control) unless value.finite?

          value
        when String, Symbol, Integer, true, false, nil then value
        else raise InvalidGraph.new(:invalid_definition, reason: :nonportable_control)
        end
      end

      def graph_digest(value:)
        Digest::SHA256.hexdigest(Legion::JSON.dump(canonical_value(value: value)))
      end

      def canonical_value(value:)
        case value
        when Hash then value.sort_by { |key, _| key.to_s }.to_h { |key, item| [key.to_s, canonical_value(value: item)] }
        when Array then value.map { |item| canonical_value(value: item) }
        when Symbol then value.to_s
        else value
        end
      end

      def graph_failure(error:)
        { success: false, error: error.code, **error.details }
      end

      def check_requirements(requires)
        requires.select do |gem_name|
          Gem::Specification.find_all_by_name(gem_name).empty?
        end
      end

      def find_or_create_chain(name)
        existing = Legion::Data::Model::Chain.where(name: name).first
        return existing.values[:id] if existing

        Legion::Data::Model::Chain.insert(name: name)
      end

      def resolve_function_id(ref)
        ext = Legion::Data::Model::Extension.where(name: ref[:extension].to_s).first
        return nil unless ext

        runner = Legion::Data::Model::Runner.where(
          extension_id: ext.values[:id],
          name:         ref[:runner].to_s
        ).first
        return nil unless runner

        func = Legion::Data::Model::Function.where(
          runner_id: runner.values[:id],
          name:      ref[:function].to_s
        ).first

        func&.values&.[](:id)
      end

      def format_relationship(rel)
        v = rel.values
        trigger = v[:trigger_id] ? Legion::Data::Model::Function.where(id: v[:trigger_id]).first : nil
        action = v[:action_id] ? Legion::Data::Model::Function.where(id: v[:action_id]).first : nil

        {
          id:         v[:id],
          name:       v[:name],
          trigger:    trigger&.values&.[](:name),
          action:     action&.values&.[](:name),
          conditions: !v[:conditions].nil?,
          active:     v[:active]
        }
      end
    end
  end
end
