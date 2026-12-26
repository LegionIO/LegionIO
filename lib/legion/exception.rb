# frozen_string_literal: true

require 'legion/context'
require 'legion/logging/helper'

module Legion
  module Exception
    class HandledTask < StandardError; end

    # Exception#exception(message) keeps the source exception's cause and
    # instance variables. Private failures may carry an entire request in
    # those fields. Retain only the public message, type and Ruby stack.
    class PrivateError < RuntimeError
      include Legion::Logging::Helper
      extend Legion::Logging::Helper

      attr_reader :error_class

      # Native exception publication inherits task, session and request IDs.
      # Isolate only the diagnostic operation and restore the caller's context.
      def self.isolate(error:, message:, sensitive: true, **)
        unless sensitive
          yield error
          return error
        end

        failure = new(error: error, message: message)
        Legion::Context.with_session(nil) do
          Legion::Context.with_task_context({}) { yield failure }
        end
        failure
      end

      def initialize(error:, message:, **)
        super(message)
        @error_class = error.class.name
        locations = error.backtrace_locations || caller_locations(1, 32)
        frames = locations.first(32).filter_map do |location|
          path = location.absolute_path&.match(%r{/lib/(legion(?:/[a-z0-9_/-]+)?\.rb)\z})
          "#{path[1]}:#{location.lineno}" if path
        end
        set_backtrace(frames)
      end
    end
  end
end
