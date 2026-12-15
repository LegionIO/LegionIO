# frozen_string_literal: true

require 'monitor'
require 'timeout'

module Legion
  module Extensions
    module Actors
      module SubscriptionRecovery
        RECOVERY_INTERVAL = 1
        STARTUP_STAGES = %i[initialize prepare activate].freeze

        private

        def subscription_startup_mutex
          initialize_actor_lifecycle
          @actor_lifecycle_mutex.synchronize { @subscription_startup_mutex ||= Monitor.new }
        end

        def with_subscription_startup(stage:)
          subscription_startup_mutex.synchronize do
            outermost = !@subscription_startup_running
            if outermost
              @subscription_startup_running = true
              @subscription_recovery_needed = false
            end
            requested = STARTUP_STAGES.index(stage)
            @subscription_startup_stage = [@subscription_startup_stage || 0, requested].max
            result = catch(:subscription_startup_deferred) do
              subscription_startup_checkpoint
              yield
              :ready
            end
            @subscription_setup_deferred = false if result == :ready && outermost
            @subscription_recovery_needed = false if result == :ready && outermost
          rescue Timeout::Error => e
            raise unless subscription_broker_blocked?

            handle_exception(e, level: :warn, operation: :subscription_alarm_recovery)
            @subscription_recovery_needed = true
            @subscription_setup_deferred = true
            @subscription_activation_uncertain = true if stage == :activate && @consumer
          ensure
            if outermost
              @subscription_startup_running = false
              schedule_subscription_recovery if @subscription_recovery_needed
            end
          end
          self
        end

        def subscription_broker_blocked?
          return false if Legion::Transport::Connection.lite_mode?

          session = Legion::Transport::Connection.session
          session.respond_to?(:blocked?) && session.blocked?
        end

        def subscription_startup_checkpoint
          throw :subscription_startup_deferred, :stopped if actor_stopping?
          return unless subscription_broker_blocked?

          @subscription_recovery_needed = true
          @subscription_setup_deferred = true
          throw :subscription_startup_deferred, :blocked
        end

        def initialize_subscription_queue
          with_subscription_startup(stage: :initialize) do
            next if @subscription_initialized

            @queue ||= queue.new
            subscription_startup_checkpoint
            @queue.channel.prefetch(prefetch) if defined? prefetch
            @subscription_initialized = true
          end
        end

        def schedule_subscription_recovery
          return if @subscription_recovery_task || actor_stopping?

          @subscription_recovery_task = schedule_subscription_retry(delay: RECOVERY_INTERVAL) do
            subscription_startup_mutex.synchronize do
              @subscription_recovery_task = nil
              target_stage = @subscription_startup_stage
              initialize_subscription_queue
              next if @subscription_setup_deferred || actor_stopping?

              prepare if target_stage >= STARTUP_STAGES.index(:prepare)
              next if @subscription_setup_deferred || actor_stopping?

              activate if target_stage >= STARTUP_STAGES.index(:activate)
            end
          end
        end
      end
    end
  end
end
