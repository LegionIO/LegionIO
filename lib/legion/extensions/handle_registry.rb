# frozen_string_literal: true

require 'legion/extensions/handle'
require 'legion/logging/helper'
require 'securerandom'

module Legion
  module Extensions
    class HandleRegistry
      include Legion::Logging::Helper

      def initialize
        @handles = {}
        @mutex = Mutex.new
        @epoch = SecureRandom.uuid.freeze
        @sequence = 0
        @generation = { epoch: @epoch, sequence: @sequence }.freeze
      end

      def register(lex_name, **attrs)
        key = normalize_name(lex_name)
        @mutex.synchronize do
          current = @handles[key]
          identity = { epoch: @epoch, sequence: @sequence + 1 }.freeze
          fields = attrs.merge(lifecycle_id: identity)
          handle = current ? current.with(**fields) : Legion::Extensions::Handle.new(lex_name: key, **fields)
          @handles[key] = immutable_handle(handle: handle)
          advance_generation
          @handles[key]
        end
      end

      def transition(lex_name, state, **)
        update(lex_name, state: state, **)
      end

      def update(lex_name, expected_lifecycle_id: nil, expected_states: nil, **attrs)
        key = normalize_name(lex_name)
        @mutex.synchronize do
          current = @handles[key]
          return if expected_lifecycle_id && current&.lifecycle_id != expected_lifecycle_id
          return if expected_states && !expected_states.include?(current&.state)

          current ||= Legion::Extensions::Handle.new(lex_name: key, lifecycle_id: { epoch: @epoch, sequence: @sequence + 1 }.freeze)
          @handles[key] = immutable_handle(handle: current.with(**attrs.except(:lifecycle_id)))
          advance_generation
          @handles[key]
        end
      end

      def fetch(lex_name)
        @mutex.synchronize { @handles[normalize_name(lex_name)] }
      end

      def all
        @mutex.synchronize { @handles.values.dup }
      end

      def snapshot(**)
        @mutex.synchronize { { generation: @generation, handles: @handles.values.dup.freeze }.freeze }
      end

      def running
        all.select(&:running?)
      end

      def loaded
        all.select(&:loaded?)
      end

      def dispatch_allowed?(lex_name)
        handle = fetch(lex_name)
        return true unless handle

        handle.dispatchable?
      end

      def delete(lex_name)
        @mutex.synchronize do
          removed = @handles.delete(normalize_name(lex_name))
          advance_generation
          removed
        end
      end

      def reset!
        @mutex.synchronize do
          result = @handles.clear
          advance_generation
          result
        end
      end

      private

      def advance_generation
        @sequence += 1
        @generation = { epoch: @epoch, sequence: @sequence }.freeze
      end

      def immutable_handle(handle:)
        Legion::Extensions::Handle.new(**immutable_metadata(value: handle.to_h)).freeze
      end

      def immutable_metadata(value:)
        case value
        when Hash then value.to_h { |key, item| [key, immutable_metadata(value: item)] }.freeze
        when Array then value.map { |item| immutable_metadata(value: item) }.freeze
        when String, Time then value.dup.freeze
        else value
        end
      end

      def normalize_name(lex_name)
        lex_name.to_s
      end
    end
  end
end
