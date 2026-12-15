# frozen_string_literal: true

module Legion
  module Metrics
    class << self
      def available?
        defined?(Prometheus::Client) ? true : false
      end

      def setup
        return unless available?
        return if @registry

        init_registry
        init_metrics
        register_event_listeners
        refresh_safety_metrics
      end

      attr_reader :registry

      def render
        return '' unless available? && @registry

        Prometheus::Client::Formats::Text.marshal(@registry)
      end

      def refresh_gauges
        return unless available? && @registry

        @metrics[:uptime].set(::Process.clock_gettime(::Process::CLOCK_MONOTONIC))
        refresh_active_workers
        refresh_rolling_window
        refresh_safety_metrics
      end

      def reset!
        Legion::Telemetry::SafetyMetrics.stop if defined?(Legion::Telemetry::SafetyMetrics)
        @registry = nil
        @metrics  = nil
        @listeners&.each { |name, block| Legion::Events.off(name, block) if defined?(Legion::Events) }
        @listeners = {}
        @window = nil
      end

      private

      def init_registry
        @registry = Prometheus::Client::Registry.new
        @metrics  = {}
      end

      def init_metrics
        @metrics[:uptime] = @registry.gauge(:legion_uptime_seconds, docstring: 'Process uptime')
        @metrics[:active_workers] = @registry.gauge(:legion_active_workers,
                                                    docstring: 'Active workers', labels: [:lifecycle_state])
        @metrics[:tasks_total] = @registry.counter(:legion_tasks_total,
                                                   docstring: 'Total tasks', labels: [:status])
        @metrics[:tasks_per_second] = @registry.gauge(:legion_tasks_per_second, docstring: 'Task throughput')
        @metrics[:error_rate] = @registry.gauge(:legion_error_rate, docstring: 'Error rate')
        @metrics[:consent_violations] = @registry.counter(:legion_consent_violations_total,
                                                          docstring: 'Consent violations')
        @metrics[:llm_requests] = @registry.counter(:legion_llm_requests_total,
                                                    docstring: 'LLM calls', labels: %i[provider model])
        @metrics[:llm_tokens] = @registry.counter(:legion_llm_tokens_total,
                                                  docstring: 'LLM tokens', labels: %i[provider model type])
        @window = Concurrent::Array.new
      end

      def register_event_listeners
        @listeners = {}

        @listeners['ingress.received'] = Legion::Events.on('ingress.received') do |_|
          @metrics[:tasks_total].increment(labels: { status: 'queued' })
        end

        @listeners['task.completed'] = Legion::Events.on('task.completed') do |_|
          @metrics[:tasks_total].increment(labels: { status: 'success' })
          @window << { time: Time.now, error: false }
        end

        @listeners['task.failed'] = Legion::Events.on('task.failed') do |_|
          @metrics[:tasks_total].increment(labels: { status: 'failure' })
          @window << { time: Time.now, error: true }
        end

        @listeners['governance.consent_violation'] = Legion::Events.on('governance.consent_violation') do |_|
          @metrics[:consent_violations].increment
        end

        @listeners['metering.recorded'] = Legion::Events.on('metering.recorded') do |event|
          provider = event[:provider].to_s
          model = event[:model_id].to_s
          @metrics[:llm_requests].increment(labels: { provider: provider, model: model })
          @metrics[:llm_tokens].increment(labels: { provider: provider, model: model, type: 'input' },
                                          by:     event[:input_tokens].to_i)
          @metrics[:llm_tokens].increment(labels: { provider: provider, model: model, type: 'output' },
                                          by:     event[:output_tokens].to_i)
        end
      end

      def refresh_safety_metrics
        return unless defined?(Legion::Telemetry::SafetyMetrics)
        return unless Legion::Telemetry::SafetyMetrics.safety_enabled?

        Legion::Telemetry::SafetyMetrics.register_prometheus_metrics
        Legion::Telemetry::SafetyMetrics.refresh_prometheus_metrics
      end

      def refresh_active_workers
        return unless defined?(Legion::Data::Model::DigitalWorker)

        Legion::Data::Model::DigitalWorker
          .group_and_count(:lifecycle_state)
          .each { |row| @metrics[:active_workers].set(row[:count], labels: { lifecycle_state: row[:lifecycle_state] }) }
      rescue StandardError => e
        Legion::Logging.debug "Metrics#refresh_active_workers failed: #{e.message}" if defined?(Legion::Logging)
        nil
      end

      def refresh_rolling_window
        cutoff = Time.now - 60
        @window.reject! { |e| e[:time] < cutoff }
        outcomes = @window.dup
        total = outcomes.size
        errors = outcomes.count { |e| e[:error] }
        @metrics[:tasks_per_second].set(total.to_f / 60.0)
        @metrics[:error_rate].set(total.positive? ? errors.to_f / total : 0.0)
      end
    end
  end
end
