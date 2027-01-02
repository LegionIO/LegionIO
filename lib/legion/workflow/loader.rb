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
                         options debug].freeze
      SCOPE_FIELDS = %i[tenant_id scope scope_kind scope_ref].freeze
      RECEIPT_FIELDS = %i[active adopted_before chain_id definition_digest relationship_ids revision success].freeze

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
          result = { success: true, chain_id: chain[:id], relationship_ids: ids, definition_digest: plan[:definition_digest],
                     revision: graph_digest(value: stored), active: plan[:active] }
          result[:adopted_before] = plan[:adopted_before] unless plan[:adopted_before].empty?
          result
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      rescue Sequel::DatabaseError => e
        handle_exception(e, level: :warn, operation: :workflow_install)
        { success: false, error: :storage_failure }
      end

      def withdraw(name:, expected_revision:, adopted_before: nil, **)
        raise InvalidGraph, :revision_required unless expected_revision.is_a?(String) && !expected_revision.empty?

        graph_transaction(name: name) do
          chain = resolve_chain(name: name)
          raise InvalidGraph, :not_found unless chain

          verify_revision!(chain: chain, expected_revision: expected_revision)
          unless adopted_before.nil?
            restored = restore_adopted_relationships!(chain: chain, adopted_before: adopted_before)
            invalidate_after_commit(model: Legion::Data::Model::Chain, ids: [chain[:id]])
            current = Legion::Data::Model::Chain.where(id: chain[:id]).first
            next({ success: true, chain_id: chain[:id], relationship_ids: relationships(chain: current).map { |row| row[:id] },
                   restored_relationship_ids: restored, revision: graph_digest(value: stored_graph(chain: current)), active: false })
          end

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

      # This is intentionally a named read. It validates an install receipt
      # against the currently active graph before a caller creates a local
      # machine-readable export for the separate withdrawal operation.
      def validate_adopted_receipt(name:, expected_revision:, receipt:, **)
        raise InvalidGraph, :revision_required unless expected_revision.is_a?(String) && !expected_revision.empty?

        graph_transaction(name: name, mutation: false) do
          chain = resolve_chain(name: name, lock: false)
          raise InvalidGraph, :not_found unless chain

          revision = verify_revision!(chain: chain, expected_revision: expected_revision)
          raise InvalidGraph, :revision_conflict unless receipt.is_a?(Hash) && receipt[:revision] == revision

          validate_current_adopted_receipt!(chain: chain, receipt: receipt)
          { success: true, chain_id: chain[:id], relationship_ids: receipt[:relationship_ids], revision: revision, receipt: receipt }
        end
      rescue InvalidGraph => e
        graph_failure(error: e)
      rescue Sequel::DatabaseError => e
        handle_exception(e, level: :warn, operation: :workflow_validate_adopted_receipt)
        { success: false, error: :storage_failure }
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
        requested_revision = expected_revision || manifest.expected_revision
        prior = verify_revision!(chain: chain, expected_revision: requested_revision)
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
          if row && row[:chain_id].nil?
            validate_unchained_adoption!(manifest: manifest, index: index, row: row, values: values,
                                         graph: { chain: chain, scope: scope, requested_revision: requested_revision })
          end
          { row: row, values: values.merge(trigger_id: trigger, action_id: action) }
        end
        adopted_before = planned.filter_map do |entry|
          row = entry[:row]
          next unless row && row[:chain_id].nil?

          before = relationship_config(row: row)
          { before: before, after: before.merge(entry[:values].slice(*CONFIG_FIELDS), chain_id: chain[:id]) }
        end
        digest = graph_digest(value: { definition: prepared[:definition].except(:expected_revision), activation: activate,
                                      endpoints: planned.map { |entry| entry[:values].slice(:trigger_id, :action_id) } })
        { chain: chain, prior_revision: prior, previous_ids: rows.map { |row| row[:id] }, relationships: planned,
          adopted_before: adopted_before, definition_digest: digest, active: active }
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
        if relationship[:relationship_id] && matches.empty?
          matches = Legion::Data::Model::Relationship.where(id: relationship[:relationship_id], chain_id: nil).all
        end
        raise InvalidGraph, :relationship_identity_conflict if relationship[:relationship_id] && matches.empty?
        raise InvalidGraph, :relationship_ambiguous if matches.size > 1

        row = matches.first
        raise InvalidGraph, :endpoint_identity_conflict if row && (row[:trigger_id] != trigger || row[:action_id] != action)

        row
      end

      def relationship_config(row:)
        portable_value(value: row.values.slice(*CONFIG_FIELDS))
      end

      def validate_unchained_adoption!(manifest:, index:, row:, values:, graph:)
        relationship = manifest.relationships[index]
        required = %i[name conditions transformation engine delay relationship_type allow_new_chains options debug active status]
        supplied = manifest.supplied_relationship_fields(index: index)
        unless graph[:chain] && manifest.chain_id == graph[:chain][:id] &&
               graph[:requested_revision].is_a?(String) && !graph[:requested_revision].empty? &&
               (required - supplied).empty?
          raise InvalidGraph, :relationship_identity_conflict
        end

        %i[name conditions transformation engine delay].each do |field|
          raise InvalidGraph, :relationship_identity_conflict unless row[field] == values[field]
        end
        raise InvalidGraph, :relationship_identity_conflict unless row[:debug] == relationship[:debug]

        previous = row[:options] ? decoded_options(value: row[:options]) : {}
        requested = portable_value(value: (relationship[:options] || {}).merge(graph[:scope]))
        validate_adoption_options!(previous: previous, requested: requested)
        values[:options] = row[:options] if previous == requested
      end

      def validate_adoption_options!(previous:, requested:)
        allowed = SCOPE_FIELDS + [:after_task_id]
        unless previous.is_a?(Hash) && requested.is_a?(Hash) && ((previous.keys | requested.keys) - allowed).empty?
          raise InvalidGraph, :relationship_identity_conflict
        end

        SCOPE_FIELDS.each do |field|
          next unless previous.key?(field)

          raise InvalidGraph, :scope_identity_conflict unless requested.key?(field) && previous[field] == requested[field]
        end
        return unless previous.key?(:after_task_id) || requested.key?(:after_task_id)

        old_cutoff = previous[:after_task_id]
        new_cutoff = requested[:after_task_id]
        unless new_cutoff.is_a?(Integer) && !new_cutoff.negative? &&
               (!previous.key?(:after_task_id) || (old_cutoff.is_a?(Integer) && !old_cutoff.negative? && new_cutoff >= old_cutoff))
          raise InvalidGraph, :relationship_identity_conflict
        end
      end

      def validate_current_adopted_receipt!(chain:, receipt:)
        raise InvalidGraph, :relationship_identity_conflict unless valid_adopted_receipt_header?(chain: chain, receipt: receipt)

        adopted = receipt[:adopted_before]
        raise InvalidGraph, :relationship_identity_conflict unless adopted.is_a?(Array) && adopted.size == receipt[:relationship_ids].size && !adopted.empty?

        ids = adopted.map { |entry| entry.dig(:before, :id) if entry.is_a?(Hash) && entry[:before].is_a?(Hash) }
        unless ids.all? { |id| id.is_a?(Integer) && id.positive? } && ids.sort == receipt[:relationship_ids].sort
          raise InvalidGraph, :relationship_identity_conflict
        end

        rows = relationships(chain: chain).to_h { |row| [row[:id], row] }
        adopted.each do |entry|
          validate_current_adopted_entry!(chain: chain, entry: entry, row: rows[entry.dig(:before, :id)])
        end
      end

      def valid_adopted_receipt_header?(chain:, receipt:)
        return false unless receipt.is_a?(Hash) && receipt.keys.sort == RECEIPT_FIELDS
        return false unless receipt[:success] == true && receipt[:active] == true
        return false unless receipt[:chain_id] == chain[:id] && chain[:active] == true
        return false unless canonical_digest?(receipt[:definition_digest]) && canonical_digest?(receipt[:revision])
        return false unless receipt[:relationship_ids].is_a?(Array)

        receipt[:relationship_ids].all? { |id| id.is_a?(Integer) && id.positive? } &&
          receipt[:relationship_ids].uniq == receipt[:relationship_ids]
      end

      def validate_current_adopted_entry!(chain:, entry:, row:)
        before = entry[:before] if entry.is_a?(Hash) && entry.keys.sort == %i[after before]
        after = entry[:after] if entry.is_a?(Hash)
        unless before.is_a?(Hash) && after.is_a?(Hash) && before.keys.sort == CONFIG_FIELDS.sort && after.keys.sort == CONFIG_FIELDS.sort &&
               before[:id].is_a?(Integer) && before[:id].positive? && before[:chain_id].nil? && before[:active] == false &&
               after[:id] == before[:id] && after[:chain_id] == chain[:id] && after[:relationship_type] == 'chain' &&
               after[:allow_new_chains] == false && after[:active] == true && row && relationship_config(row: row) == after
          raise InvalidGraph, :relationship_identity_conflict
        end

        preserved = %i[id name trigger_id action_id conditions transformation engine delay debug]
        raise InvalidGraph, :relationship_identity_conflict unless before.values_at(*preserved) == after.values_at(*preserved)

        old_options = before[:options] ? decoded_options(value: before[:options]) : {}
        new_options = after[:options] ? decoded_options(value: after[:options]) : {}
        validate_adoption_options!(previous: old_options, requested: new_options)
      end

      def canonical_digest?(value)
        value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
      end

      def restore_adopted_relationships!(chain:, adopted_before:)
        unless chain[:active] == false && adopted_before.is_a?(Array) && !adopted_before.empty? &&
               adopted_before.all? { |entry| entry.is_a?(Hash) && entry.keys.sort == %i[after before] }
          raise InvalidGraph, :relationship_identity_conflict
        end

        ids = adopted_before.map { |entry| entry[:before].is_a?(Hash) && entry[:before][:id] }
        raise InvalidGraph, :relationship_identity_conflict unless ids.all?(Integer) && ids.uniq == ids

        adopted_before.each do |entry|
          before = entry[:before]
          after = entry[:after]
          unless after.is_a?(Hash) && before.keys == after.keys && (before.keys - CONFIG_FIELDS).empty? &&
                 before[:chain_id].nil? && before[:active] == false && after[:chain_id] == chain[:id] &&
                 before.values_at(:id, :name, :trigger_id, :action_id, :conditions, :transformation, :engine, :delay, :debug) ==
                 after.values_at(:id, :name, :trigger_id, :action_id, :conditions, :transformation, :engine, :delay, :debug)
            raise InvalidGraph, :relationship_identity_conflict
          end

          old_options = before[:options] ? decoded_options(value: before[:options]) : {}
          new_options = after[:options] ? decoded_options(value: after[:options]) : {}
          validate_adoption_options!(previous: old_options, requested: new_options)
          row = Legion::Data::Model::Relationship.where(id: before[:id], chain_id: chain[:id]).first
          current = relationship_config(row: row) if row
          raise InvalidGraph, :relationship_identity_conflict unless row && row[:active] == false && current.except(:active) == after.except(:active)

          update_record(model: Legion::Data::Model::Relationship, record: row, values: before.except(:id))
          invalidate_after_commit(model: Legion::Data::Model::Relationship, ids: [row[:id]])
        end
        ids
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
          next if row[:chain_id].nil? && !previous.key?(field)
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
            values = entry[:values]
            values = values.merge(chain_id: chain[:id]) if entry[:row][:chain_id].nil?
            update_record(model: Legion::Data::Model::Relationship, record: entry[:row], values: values)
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
        relationships = plan[:relationships].map { |entry| entry[:values].merge(relationship_id: entry[:row]&.[](:id)) }
        result = { success: true, definition_digest: plan[:definition_digest], prior_revision: plan[:prior_revision],
                   chain_id: plan[:chain]&.[](:id), relationships: relationships,
                   active: plan[:active], errors: [] }
        result[:adopted_before] = plan[:adopted_before] unless plan[:adopted_before].empty?
        result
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
