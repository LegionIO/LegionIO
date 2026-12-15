# frozen_string_literal: true

require 'concurrent'

module Legion
  module Readiness
    REQUIRED_COMPONENTS = %i[settings crypt transport cache data extensions api].freeze
    OPTIONAL_COMPONENTS = %i[rbac llm apollo gaia identity].freeze
    COMPONENTS = (REQUIRED_COMPONENTS + OPTIONAL_COMPONENTS).freeze
    DRAIN_TIMEOUT = 5

    @status = Concurrent::Hash.new
    @status_mutex = Mutex.new

    class << self
      attr_reader :status

      def mark_ready(component)
        @status_mutex.synchronize { @status[component.to_sym] = true }
        Legion::Logging.info "[Readiness] #{component} is ready" if defined?(Legion::Logging)
      end

      def mark_not_ready(component)
        @status_mutex.synchronize { @status[component.to_sym] = false }
        Legion::Logging.debug "[Readiness] #{component} is not ready" if defined?(Legion::Logging)
      end

      def mark_skipped(component)
        @status_mutex.synchronize { @status[component.to_sym] = :skipped }
        Legion::Logging.debug "[Readiness] #{component} skipped (optional)" if defined?(Legion::Logging)
      end

      def ready?(component = nil)
        if component
          result = @status_mutex.synchronize { [true, :skipped].include?(@status[component.to_sym]) }
          Legion::Logging.warn "[Readiness] #{component} is not ready" if !result && defined?(Legion::Logging)
          return result
        end

        not_ready = @status_mutex.synchronize do
          COMPONENTS.reject { |c| [true, :skipped].include?(@status[c]) }
        end
        not_ready.each { |c| Legion::Logging.warn "[Readiness] #{c} is not ready" } if !not_ready.empty? && defined?(Legion::Logging)
        not_ready.empty?
      end

      def wait_until_not_ready(*components, timeout: DRAIN_TIMEOUT)
        deadline = Time.now + timeout
        loop do
          ready = @status_mutex.synchronize { components.all? { |c| @status[c] != true } }
          break if ready
          break if Time.now > deadline

          sleep(0.1)
        end
      end

      def reset
        @status_mutex.synchronize { @status.clear }
      end

      def to_h
        @status_mutex.synchronize do
          COMPONENTS.to_h do |c|
            val = @status[c]
            [c, [true, :skipped].include?(val)]
          end
        end
      end
    end
  end
end
