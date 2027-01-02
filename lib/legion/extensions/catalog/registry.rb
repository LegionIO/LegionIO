# frozen_string_literal: true

require 'digest'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Catalog
      module Registry
        extend Legion::Logging::Helper

        @capabilities = []
        @by_name = {}
        @mutex = Mutex.new
        @on_change_callbacks = []

        module_function

        def operation_snapshot(scope:, **)
          before = Legion::Extensions.extension_handle_registry.snapshot
          scan = { reasons: [], operations: [], offers: [], unavailable: [], sources: [], suppliers: [], destinations: [] }
          scan[:reasons] << :extensions_not_ready unless Legion::Readiness.ready?(:extensions)
          selected = inventory_scope(scope: scope, handles: before.fetch(:handles), scan: scan)
          workflows = workflow_inventory(scan: scan)
          selected.each { |handle| enumerate_handle(handle: handle, scope: scope, scan: scan) }
          verify_inventory(before: before, workflows: workflows, scope: scope, scan: scan)
          inventory_result(before: before, workflows: workflows, scan: scan)
        rescue IOError, SystemCallError, Sequel::DatabaseError => e
          handle_exception(e, level: :warn, operation: :operation_snapshot)
          scan[:reasons] << :inventory_source_unavailable
          inventory_result(before: before, workflows: workflows || [], scan: scan)
        end

        def inventory_result(before:, workflows:, scan:)
          result = { version: 1, generation: before.fetch(:generation), complete: scan[:reasons].empty?,
                     reasons: scan[:reasons].uniq, operations: scan[:operations], offers: scan[:offers],
                     workflows: workflows, unavailable: scan[:unavailable] }
          result[:catalog_revision] = inventory_digest(value: result)
          immutable_inventory(value: result)
        end

        def inventory_scope(scope:, handles:, scan:)
          if scope.is_a?(Hash) && scope[:kind].to_s == 'local' && (scope.keys - [:kind]).empty?
            scan[:scope] = { kind: :local }
            return handles
          end
          if scope.is_a?(Hash) && scope[:kind].to_s == 'owner' && scope[:owner].is_a?(String) && (scope.keys - %i[kind owner]).empty?
            scan[:scope] = { kind: :owner, owner: scope[:owner] }
            scan[:reasons] << :workflow_scope_unavailable
            selected = handles.select do |handle|
              [handle.lex_name, handle.gem_name, *handle.runner_entries.map { |runner| runner[:extension_class]&.name }].include?(scope[:owner])
            end
            scan[:reasons] << :owner_inventory_unavailable if selected.empty?
            return selected
          end
          scan[:scope] = { kind: :local }
          scan[:reasons] << :scope_selection_unavailable
          handles
        end

        def enumerate_handle(handle:, scope:, scan:)
          unless handle.dispatchable?
            scan[:unavailable] << { extension: handle.lex_name, state: handle.state, reload_state: handle.reload_state }
            scan[:reasons] << :extension_unavailable
            return
          end
          handle.runner_entries.each do |runner|
            runner.fetch(:class_methods).each do |function, metadata|
              operation = inventory_operation(handle: handle, runner: runner, function: function, scan: scan)
              scan[:operations] << operation
              definition = metadata[:definition] || {}
              scan[:offers] << operation.merge(kind: :operation) if definition[:behavior]
              enumerate_descriptors(supplier: definition[:descriptor_source], operation: operation, scope: scope, scan: scan)
            end
          end
        end

        def inventory_operation(handle:, runner:, function:, scan:)
          metadata = runner.fetch(:class_methods).fetch(function)
          definition = metadata[:definition] || {}
          source = metadata[:source]
          scan[:sources] << source if source
          scan[:reasons] << :source_unavailable unless source
          binding = inventory_binding(value: definition[:entry_binding], scan: scan)
          supplier = definition[:descriptor_source]
          supplier_identity = inventory_supplier_identity(supplier: supplier, method_name: :operation_descriptors, scan: scan) if supplier
          destination = inventory_destination(runner: runner, function: function, scan: scan)
          scan[:destinations] << [runner, function, destination]
          { extension: handle.lex_name, runner: runner[:runner_name].to_s, runner_class: runner[:runner_class], function: function.to_s,
            function_id: destination&.[](:verified) ? destination.dig(:function, :id) : nil,
            owner: runner[:extension_name], native_destination: destination, descriptor_source: supplier_identity,
            lifecycle_generation: handle.lifecycle_id, source: { gem: handle.gem_name, version: handle.active_version&.to_s,
                                                               revision: handle.spec&.metadata&.[]('source_revision'), digest: source&.[](:digest) },
            args: metadata[:args], inputs: definition[:inputs], outputs: definition[:outputs], behavior: definition[:behavior],
            description: definition[:description] || definition[:desc], effects: definition[:effects], limitations: definition[:limitations],
            availability: { state: handle.state, dispatchable: handle.dispatchable? && (!destination || destination[:verified]) &&
              (!destination || destination.values_at(:extension, :runner, :function).all? do |row|
                row[:active] == true
              end),
                            registered: destination&.[](:verified) == true, remote_invocable: destination&.dig(:function, :remote_invocable) },
            scope: scan[:scope], entry_binding: binding }
        end

        def inventory_binding(value:, scan:)
          return unless value

          value.to_h do |key, item|
            if key.to_sym == :origin_resolver
              [key, inventory_supplier_identity(supplier: item, method_name: :resolve_origin, scan: scan)]
            else
              [key, item]
            end
          end
        end

        def inventory_supplier_identity(supplier:, method_name:, scan:)
          unless supplier.is_a?(Module) && supplier.name && supplier.respond_to?(method_name)
            scan[:reasons] << :descriptor_source_unavailable
            return
          end
          path, line = supplier.method(method_name).source_location
          unless path && File.file?(path)
            scan[:reasons] << :source_unavailable
            return
          end
          source = { path: File.expand_path(path), line: line, digest: Digest::SHA256.file(path).hexdigest }
          scan[:sources] << source
          { owner: supplier.name, source: { digest: source[:digest], line: line } }
        end

        def enumerate_descriptors(supplier:, operation:, scope:, scan:)
          return unless supplier
          return unless operation[:descriptor_source]

          descriptors = supplier.operation_descriptors(scope: scope)
          unless descriptors.is_a?(Array) && descriptors.all? do |item|
            item.is_a?(Hash) && ((item[:provider_key].is_a?(String) && !item[:provider_key].empty?) || item[:provider_key].is_a?(Symbol))
          end
            scan[:reasons] << :invalid_descriptors
            return
          end
          captured = immutable_inventory(value: descriptors)
          scan[:suppliers] << [supplier, captured]
          parent = operation.slice(:extension, :runner, :runner_class, :function, :function_id, :lifecycle_generation, :source)
          captured.each do |descriptor|
            scan[:offers] << descriptor.slice(:provider_key, :behavior, :description, :inputs, :outputs, :effects, :limitations,
                                              :source, :availability, :scope).merge(kind: :local_calculation, parent_operation: parent)
          end
        rescue FrozenError
          raise
        rescue IOError, SystemCallError, RuntimeError => e
          handle_exception(e, level: :warn, operation: :operation_descriptors, owner: supplier.name)
          scan[:reasons] << :descriptor_source_failed
        end

        def inventory_destination(runner:, function:, scan:)
          return unless Legion::Settings[:data][:connected] == true

          extensions = Legion::Data::Model::Extension.where(name: runner[:extension_name]).all
          unless extensions.one?
            scan[:reasons] << :extension_identity_unavailable
            return
          end

          runners = Legion::Data::Model::Runner.where(extension_id: extensions.first.values[:id], name: runner[:runner_name]).all
          unless runners.one?
            scan[:reasons] << :runner_identity_unavailable
            return
          end

          functions = Legion::Data::Model::Function.where(runner_id: runners.first.values[:id], name: function.to_s).all
          unless functions.one?
            scan[:reasons] << :function_identity_unavailable
            return
          end
          verified = runner[:extension_class].is_a?(Module) && extensions.first.values[:namespace] == runner[:extension_class].name &&
                     runners.first.values[:namespace] == runner[:runner_class]
          scan[:reasons] << :destination_namespace_mismatch unless verified
          { verified: verified, extension: extensions.first.values.slice(:id, :name, :namespace, :active, :exchange),
            runner:    runners.first.values.slice(:id, :name, :namespace, :active, :queue),
            function:  functions.first.values.slice(:id, :name, :active, :args, :remote_invocable) }
        end

        def workflow_inventory(scan:)
          return [] unless scan[:scope][:kind] == :local

          unless Legion::Settings[:data][:connected] == true && defined?(Legion::Data::Model::Chain) && defined?(Legion::Data::Model::Relationship)
            scan[:reasons] << :workflow_inventory_unavailable
            return []
          end
          Legion::Data::Model::Chain.order(:id).all.map do |chain|
            { chain:         chain.values.slice(:id, :name, :active),
              relationships: Legion::Data::Model::Relationship.where(chain_id: chain.values[:id]).order(:id).all.map do |relationship|
                relationship.values.slice(:id, :chain_id, :name, :trigger_id, :action_id, :conditions, :transformation, :engine, :delay,
                                          :allow_new_chains, :active, :status, :relationship_type, :options)
              end }
          end
        end

        def verify_inventory(before:, workflows:, scope:, scan:)
          scan[:reasons] << :inventory_empty if before.fetch(:handles).empty?
          scan[:suppliers].each do |supplier, captured|
            scan[:reasons] << :descriptors_changed unless immutable_inventory(value: supplier.operation_descriptors(scope: scope)) == captured
          rescue FrozenError
            raise
          rescue IOError, SystemCallError, RuntimeError => e
            handle_exception(e, level: :warn, operation: :verify_operation_descriptors, owner: supplier.name)
            scan[:reasons] << :descriptor_source_failed
          end
          scan[:destinations].each do |runner, function, captured|
            scan[:reasons] << :destination_changed unless inventory_destination(runner: runner, function: function, scan: scan) == captured
          end
          scan[:sources].each do |source|
            scan[:reasons] << :source_changed unless File.file?(source[:path]) && Digest::SHA256.file(source[:path]).hexdigest == source[:digest]
          end
          scan[:reasons] << :lifecycle_changed if Legion::Extensions.extension_handle_registry.snapshot[:generation] != before[:generation]
          scan[:reasons] << :extensions_not_ready unless Legion::Readiness.ready?(:extensions)
          scan[:reasons] << :workflow_changed unless workflow_inventory(scan: scan) == workflows
          identities = scan[:operations].map { |operation| operation.values_at(:runner_class, :function) }
          scan[:reasons] << :operation_identity_conflict if identities.uniq.size != identities.size
          offers = scan[:offers].select { |offer| offer[:kind] == :local_calculation }
          keys = offers.map { |offer| [offer[:parent_operation], offer[:provider_key]] }
          scan[:reasons] << :descriptor_identity_conflict if keys.uniq.size != keys.size
        end

        def immutable_inventory(value:)
          case value
          when Hash then value.to_h { |key, item| [immutable_inventory(value: key), immutable_inventory(value: item)] }.freeze
          when Array then value.map { |item| immutable_inventory(value: item) }.freeze
          when String then value.dup.freeze
          when Symbol, Numeric, true, false, nil then value
          else raise TypeError, 'operation inventory metadata must contain portable values'
          end
        end

        def inventory_digest(value:)
          canonical = case value
                      when Hash then value.sort_by { |key, _| key.to_s }.to_h { |key, item| [key.to_s, inventory_digest(value: item)] }
                      when Array then value.map { |item| inventory_digest(value: item) }
                      else value
                      end
          Digest::SHA256.hexdigest(Legion::JSON.dump(canonical))
        end

        private_class_method :inventory_result, :inventory_scope, :enumerate_handle, :inventory_operation, :inventory_binding, :inventory_supplier_identity,
                             :enumerate_descriptors, :inventory_destination, :workflow_inventory, :verify_inventory,
                             :immutable_inventory, :inventory_digest

        def register(capability)
          @mutex.synchronize do
            return if @by_name.key?(capability.name)

            @capabilities << capability
            @by_name[capability.name] = capability
          end
          notify_change
        end

        def unregister(name)
          @mutex.synchronize do
            cap = @by_name.delete(name)
            @capabilities.delete(cap) if cap
            return unless cap
          end
          notify_change
        end

        def unregister_extension(extension_name)
          @mutex.synchronize do
            removed = @capabilities.select { |c| c.extension == extension_name }
            removed.each do |cap|
              @by_name.delete(cap.name)
              @capabilities.delete(cap)
            end
            return if removed.empty?
          end
          notify_change
        end

        def capabilities
          @mutex.synchronize { @capabilities.dup.freeze }
        end

        def find(name:)
          @mutex.synchronize { @by_name[name] }
        end

        def find_by_intent(text)
          @mutex.synchronize do
            @capabilities.select { |c| c.matches_intent?(text) }
          end
        end

        def for_mcp
          @mutex.synchronize { @capabilities.dup }
        end

        def find_by_mcp_name(mcp_name)
          @mutex.synchronize do
            @capabilities.find { |cap| cap.to_mcp_tool[:name] == mcp_name }
          end
        end

        def for_override(tool_name)
          @mutex.synchronize do
            normalized = tool_name.downcase.tr('-', '_')
            @capabilities.find do |cap|
              cap.function.downcase == normalized ||
                cap.name.downcase.end_with?(normalized) ||
                cap.tags.any? { |t| t.downcase == normalized }
            end
          end
        end

        def count
          @mutex.synchronize { @capabilities.length }
        end

        def on_change(&block)
          @mutex.synchronize { @on_change_callbacks << block }
        end

        def reset!
          @mutex.synchronize do
            @capabilities.clear
            @by_name.clear
            @on_change_callbacks.clear
          end
        end

        def notify_change
          callbacks = @mutex.synchronize { @on_change_callbacks.dup }
          callbacks.each do |cb|
            cb.call
          rescue StandardError => e
            Legion::Logging.warn("Catalog::Registry on_change error: #{e.message}")
          end
        end

        private_class_method :notify_change
      end
    end
  end
end
