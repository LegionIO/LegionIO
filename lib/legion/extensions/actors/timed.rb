# frozen_string_literal: true

require 'concurrent/timer_task'
require 'concurrent/scheduled_task'

module Legion
  module Extensions
    module Actors
      # TimerTask#shutdown stops scheduling but does not join an admitted callback.
      # Admission, cancellation and delayed start share one lock. The runner never
      # holds that lock while doing work.
      module Timed
        def cancel(**)
          return unless @timer_lock

          log.debug { "Cancelling timer for #{self.class}" }
          @timer_lock.synchronize do
            @timer_cancelled = true
            @timer&.shutdown
          end
          @delayed_start&.cancel
        end

        def timer_drained?(**)
          return true unless @timer_lock

          @timer_lock.synchronize { @timer_cancelled && !@executing }
        end

        def wait_for_timer(deadline:, initiator: Thread.current, **)
          return true unless @timer_lock

          @timer_lock.synchronize do
            return false if @executing.equal?(initiator)

            while @executing && (remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)).positive?
              @timer_idle.wait(@timer_lock, remaining)
            end
            @timer_cancelled && !@executing
          end
        end

        private

        def start_timer(delay: 0, **)
          return unless enabled?

          @timer_lock = Mutex.new
          @timer_idle = ConditionVariable.new
          @timer_cancelled = false
          @executing = false
          @timer = Concurrent::TimerTask.new(execution_interval: time, run_now: run_now?) do
            next unless admit_tick?

            begin
              yield
            rescue StandardError => e
              # TimerTask records exceptions in the executor. Report the
              # original error before handing it back to that executor.
              handle_exception(e, level: :error, handled: false, operation: :timer_tick)
              raise
            ensure
              @timer_lock.synchronize do
                @executing = false
                @timer_idle.broadcast
              end
            end
          end
          return @timer.execute unless delay.positive?

          @delayed_start = Concurrent::ScheduledTask.execute(delay) do
            @timer_lock.synchronize { @timer.execute unless @timer_cancelled }
          end
        end

        def admit_tick?(**)
          @timer_lock.synchronize do
            return false if @timer_cancelled || @executing

            @executing = Thread.current
          end
        end
      end
    end
  end
end
