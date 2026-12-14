# frozen_string_literal: true

module Legion
  module Cluster
    class Leader
      HEARTBEAT_INTERVAL = 10 # seconds
      LOCK_NAME = 'legion_leader'

      attr_reader :node_id

      def initialize(node_id: SecureRandom.uuid)
        @node_id = node_id
        @state_mutex = Mutex.new
        @lifecycle_mutex = Mutex.new
        @is_leader = false
        @heartbeat_thread = nil
        @running = false
        @generation = 0
      end

      def start
        @lifecycle_mutex.synchronize do
          return @heartbeat_thread if @heartbeat_thread&.alive?

          @state_mutex.synchronize do
            @running = true
            @generation += 1
          end
          generation = @state_mutex.synchronize { @generation }
          @heartbeat_thread = Thread.new { election_loop(generation: generation) }
        end
      end

      def stop(deadline: nil, **)
        @lifecycle_mutex.synchronize do
          @state_mutex.synchronize { @running = false }
          thread = @heartbeat_thread
          remaining = [deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC), 0].max if deadline
          return false if thread&.alive? && !thread.join(remaining || (HEARTBEAT_INTERVAL + 2))

          resign if leader?
          @heartbeat_thread = nil
          true
        end
      end

      def is_leader # rubocop:disable Naming/PredicatePrefix
        @state_mutex.synchronize { @is_leader }
      end

      def leader?
        @state_mutex.synchronize { @is_leader }
      end

      private

      def election_loop(generation:)
        while running?(generation: generation)
          attempt_election(generation: generation)
          break unless running?(generation: generation)

          sleep(HEARTBEAT_INTERVAL)
        end
      ensure
        resign
      end

      def running?(generation:)
        @state_mutex.synchronize { @running && @generation == generation }
      end

      def attempt_election(generation: nil)
        acquired = Lock.acquire(name: LOCK_NAME)
        release = @state_mutex.synchronize do
          valid = acquired && (generation.nil? || (@running && @generation == generation))
          @is_leader = true if valid
          @is_leader = false unless valid
          acquired && !valid
        end
        Lock.release(name: LOCK_NAME) if release
      rescue StandardError => e
        Legion::Logging.warn "Leader#attempt_election failed: #{e.message}" if defined?(Legion::Logging)
        @state_mutex.synchronize { @is_leader = false }
      end

      def resign
        was_leader = @state_mutex.synchronize { @is_leader }
        Lock.release(name: LOCK_NAME) if was_leader
        @state_mutex.synchronize { @is_leader = false }
      end
    end
  end
end
