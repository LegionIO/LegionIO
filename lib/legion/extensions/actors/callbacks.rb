# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Extensions
    module Actors
      # Cancellation closes admission under the same lock used to enter
      # work. The worker itself never waits for a callback to return.
      module Callbacks
        include Legion::Logging::Helper

        def wait_for_callbacks(deadline:, initiator: Thread.current, **)
          callback_lock.synchronize do
            return false unless @callbacks_closed
            return false if @callback_threads&.key?(initiator)

            @callback_idle ||= ConditionVariable.new
            while @callback_threads&.any?
              remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              return false unless remaining.positive?

              @callback_idle.wait(callback_lock, remaining)
            end
            true
          end
        end

        private

        def callback_lock
          @callback_lock ||= Mutex.new
        end

        def stop_callbacks(**)
          callback_lock.synchronize do
            @callbacks_closed = true
            !@callback_threads&.any?
          end
        end

        def with_callback(**)
          admitted = callback_lock.synchronize do
            next false if @callbacks_closed

            @callback_threads ||= Hash.new(0)
            @callback_threads[Thread.current] += 1
          end
          return false unless admitted

          yield
          true
        ensure
          if admitted
            callback_lock.synchronize do
              @callback_threads[Thread.current] -= 1
              @callback_threads.delete(Thread.current) if @callback_threads[Thread.current].zero?
              @callback_idle&.broadcast if @callback_threads.empty?
            end
          end
        end
      end
    end
  end
end
