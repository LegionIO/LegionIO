# frozen_string_literal: true

require 'yaml'

module Legion
  module Workflow
    class Manifest
      attr_reader :name, :version, :description, :requires, :relationships, :settings,
                  :chain_id, :tenant_id, :scope, :scope_kind, :scope_ref, :active, :options, :expected_revision

      def initialize(path: nil, definition: nil, **)
        raise ArgumentError, 'provide exactly one workflow path or definition' unless [!path.nil?, !definition.nil?].count(true) == 1

        raw = path ? YAML.safe_load_file(path, symbolize_names: true) : copy_value(value: definition)
        raise ArgumentError, 'workflow definition must be a Hash' unless raw.is_a?(Hash)

        @definition = raw
        @name = raw[:name]
        @version = raw[:version]
        @description = raw[:description]
        @requires = raw[:requires] || []
        @relationships = parse_relationships(raw[:relationships] || [])
        @settings = raw[:settings] || {}
        @chain_id, @tenant_id, @scope, @scope_kind, @scope_ref = raw.values_at(:chain_id, :tenant_id, :scope, :scope_kind, :scope_ref)
        @active, @options, @expected_revision = raw.values_at(:active, :options, :expected_revision)
      end

      def definition
        copy_value(value: @definition.merge(relationships: relationships, settings: settings))
      end

      def supplied_relationship_fields(index:, **)
        @definition.fetch(:relationships).fetch(index).keys
      end

      def valid?
        errors.empty?
      end

      def errors
        errs = []
        errs << 'name is required' unless name
        errs << 'name must be a nonempty String' unless name.is_a?(String) && !name.strip.empty?
        errs << 'at least one relationship is required' if relationships.empty?
        errs << 'active must be boolean' unless active.nil? || active == true || active == false
        errs << 'options must be a Hash' if options && !options.is_a?(Hash)
        relationships.each_with_index do |rel, i|
          errs << "relationship #{i}: trigger is required" unless rel[:trigger]
          errs << "relationship #{i}: action is required" unless rel[:action]
          errs << "relationship #{i}: options must be a Hash" if rel[:options] && !rel[:options].is_a?(Hash)
          errs << "relationship #{i}: active must be boolean" unless [nil, true, false].include?(rel[:active])
          %i[trigger action].each do |key|
            next unless rel[key]

            %i[extension runner function].each do |field|
              errs << "relationship #{i}: #{key}.#{field} is required" unless rel[key][field]
            end
          end
        end
        errs
      end

      private

      def parse_relationships(rels)
        rels.map do |rel|
          rel.merge(
            name:             rel[:name],
            trigger:          rel[:trigger],
            action:           rel[:action],
            conditions:       rel[:conditions],
            transformation:   rel[:transformation],
            delay:            rel.fetch(:delay, 0),
            allow_new_chains: rel.fetch(:allow_new_chains, false)
          )
        end
      end

      def copy_value(value:)
        case value
        when Hash then value.to_h { |key, item| [key.is_a?(String) ? key.to_sym : key, copy_value(value: item)] }
        when Array then value.map { |item| copy_value(value: item) }
        when String then value.dup
        else value
        end
      end
    end
  end
end
