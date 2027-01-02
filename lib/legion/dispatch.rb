# frozen_string_literal: true

require 'legion/dispatch/local'

module Legion
  module Dispatch
    @dispatcher_lock = Mutex.new

    class << self
      def dispatcher
        @dispatcher_lock.synchronize do
          return @dispatcher if @admission_closed

          @dispatcher ||= Legion::Dispatch::Local.new
        end
      end

      def resume!(**)
        @dispatcher_lock.synchronize { @admission_closed = false }
      end

      def submit(&)
        @dispatcher_lock.synchronize do
          return false if @admission_closed

          @dispatcher ||= Legion::Dispatch::Local.new
          @dispatcher.submit(&)
        end
      end

      def shutdown(**)
        current = @dispatcher_lock.synchronize { @dispatcher }
        current&.stop(**)
      end

      def reset!(reopen: true, **)
        current = @dispatcher_lock.synchronize do
          @admission_closed = true
          @dispatcher
        end

        # Don't hold the lock while a job finishes. Retain the original pool
        # until it terminates so a retry cannot start a second generation.
        return false if current && !current.stop(**)

        @dispatcher_lock.synchronize do
          if @dispatcher.equal?(current)
            @dispatcher = nil
            @admission_closed = !reopen
          end
        end
        true
      end
    end
  end
end
