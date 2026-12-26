# frozen_string_literal: true

require 'concurrent-ruby'
require 'legion/logging/helper'
require 'legion/service/settings'

module Legion
  module Dispatch
    class Local
      include Legion::Logging::Helper

      def initialize(pool_size: nil)
        max = pool_size || Legion::Settings.dig(:dispatch, :local_pool_size) || 8
        @pool = Concurrent::FixedThreadPool.new(max)
      end

      def start; end

      def submit(&block)
        @pool.post do
          thread = Thread.current
          previous = thread.thread_variable_get(:legion_local_dispatcher)
          thread.thread_variable_set(:legion_local_dispatcher, self)
          block.call
        rescue StandardError => e
          handle_exception(e, level: :error, operation: :dispatch_local_job)
        ensure
          thread.thread_variable_set(:legion_local_dispatcher, previous)
        end
      end

      def stop(timeout: Legion::Settings[:extensions][:shutdown_timeout], initiator: Thread.current, **)
        # A pool stops accepting work as soon as shutdown is requested. A
        # later drain must still wait for its queued and running jobs.
        @pool.shutdown if @pool.running?
        return false if initiator.thread_variable_get(:legion_local_dispatcher).equal?(self)

        @pool.wait_for_termination(timeout)
      end

      def capacity
        {
          pool_size:    @pool.max_length,
          queue_length: @pool.queue_length,
          running:      @pool.running?
        }
      end
    end
  end
end
