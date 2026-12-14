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
      end

      def start
        @lifecycle_mutex.synchronize do
          return @heartbeat_thread if @heartbeat_thread&.alive?

          @state_mutex.synchronize { @running = true }
          @heartbeat_thread = Thread.new { election_loop }
        end
      end

      def stop
        @lifecycle_mutex.synchronize do
          @state_mutex.synchronize { @running = false }
          @heartbeat_thread&.join(HEARTBEAT_INTERVAL + 2)
          resign if leader?
          @heartbeat_thread = nil
        end
      end

      def is_leader # rubocop:disable Naming/PredicatePrefix
        @state_mutex.synchronize { @is_leader }
      end

      def leader?
        @state_mutex.synchronize { @is_leader }
      end

      private

      def election_loop
        while running?
          attempt_election
          sleep(HEARTBEAT_INTERVAL)
        end
      end

      def running?
        @state_mutex.synchronize { @running }
      end

      def attempt_election
        acquired = Lock.acquire(name: LOCK_NAME)
        @state_mutex.synchronize { @is_leader = !!acquired }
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
