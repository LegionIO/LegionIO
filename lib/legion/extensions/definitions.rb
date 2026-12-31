# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Extensions
    module Definitions
      include Legion::Logging::Helper

      DEFAULTS = {
        remote_invocable:  true,
        mcp_exposed:       true,
        idempotent:        false,
        risk_tier:         :standard,
        tags:              [],
        requires:          [],
        inputs:            {},
        outputs:           {},
        behavior:          nil,
        descriptor_source: nil,
        entry_binding:     nil
      }.freeze

      def definition(method_name, **opts)
        stored = copy_definition_value(value: DEFAULTS.merge(opts))
        own_definitions[method_name.to_sym] = stored
        copy_definition_value(value: stored)
      end

      def definitions
        values = if respond_to?(:superclass) && superclass.respond_to?(:definitions)
                   superclass.definitions.merge(own_definitions)
                 else
                   own_definitions
                 end
        copy_definition_value(value: values)
      end

      def definition_for(method_name)
        definitions[method_name.to_sym]
      end

      private

      def copy_definition_value(value:)
        case value
        when Hash then value.to_h { |key, item| [key, copy_definition_value(value: item)] }
        when Array then value.map { |item| copy_definition_value(value: item) }
        when String then value.dup
        else value
        end
      end

      def own_definitions
        @own_definitions ||= {}
      end
    end
  end
end
