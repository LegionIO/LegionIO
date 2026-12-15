# frozen_string_literal: true

module Legion
  module Extensions
    module Actors
      module SubscriptionRetries
        private

        def schedule_subscription_retry(delay:, &operation)
          task = nil
          @actor_lifecycle_mutex.synchronize do
            return if @actor_stopping

            task = Concurrent::ScheduledTask.new(delay) do
              run_operation = @actor_lifecycle_mutex.synchronize do
                started = !@actor_stopping
                @subscription_retries[task] = Thread.current if started
                started
              end
              operation.call if run_operation
            end
            task.add_observer do |_time, _value, error|
              handle_exception(error, level: :error, operation: :subscription_retry) if error && !error.is_a?(Concurrent::CancelledOperationError)
            ensure
              complete_subscription_retry(task: task)
            end
            # Reserve ownership before the delivery callback can return or stop can cancel.
            (@subscription_retries ||= {})[task] = nil
          end
          task.execute
        rescue StandardError => e
          task&.cancel
          complete_subscription_retry(task: task) if task
          handle_exception(e, level: :error, operation: :subscription_retry_schedule)
        end

        def complete_subscription_retry(task:)
          return unless task

          @actor_lifecycle_mutex.synchronize do
            @subscription_retries.delete(task)
            @actor_lifecycle_condition.broadcast
          end
        end

        def await_subscription_retries(deadline:)
          @actor_lifecycle_mutex.synchronize do
            return false if @subscription_retries&.value?(Thread.current)

            until @subscription_retries.nil? || @subscription_retries.empty?
              remaining = shutdown_remaining(deadline: deadline)
              return false if remaining && remaining <= 0

              @actor_lifecycle_condition.wait(@actor_lifecycle_mutex, remaining)
            end
          end
          true
        end

        def settle_retry_delivery(queue:, channel:, delivery_tag:, published:)
          return false unless channel.open? && queue.channel.equal?(channel)

          connection = channel.connection if channel.respond_to?(:connection)
          return false if connection.respond_to?(:recovering_from_network_failure?) &&
                          connection.recovering_from_network_failure?

          if published
            channel.acknowledge(delivery_tag)
          else
            channel.reject(delivery_tag, false)
          end
        end

        def requeue_retry_delivery(channel:, queue:, delivery_tag:)
          return false unless channel.open? && queue.channel.equal?(channel)

          connection = channel.connection if channel.respond_to?(:connection)
          return false if connection.respond_to?(:recovering_from_network_failure?) &&
                          connection.recovering_from_network_failure?

          channel.reject(delivery_tag, true)
          true
        rescue StandardError => e
          handle_exception(e, level: :error, operation: :subscription_retry_requeue)
          false
        end
      end
    end
  end
end
