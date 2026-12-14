# frozen_string_literal: true

module Legion
  module Telemetry
    class SlidingWindow
      def initialize(window_seconds)
        @window = window_seconds
        @entries = []
        @mutex = Mutex.new
      end

      def push(**entry)
        @mutex.synchronize do
          @entries << entry.merge(at: Time.now)
          prune!
        end
      end

      def count
        @mutex.synchronize do
          prune!
          @entries.size
        end
      end

      def count_for(**filters)
        @mutex.synchronize do
          prune!
          @entries.count { |e| filters.all? { |k, v| e[k] == v } }
        end
      end

      def entries_matching(**filters)
        @mutex.synchronize do
          prune!
          @entries.select { |e| filters.all? { |k, v| e[k] == v } }
        end
      end

      private

      def prune!
        cutoff = Time.now - @window
        @entries.reject! { |e| e[:at] < cutoff }
      end
    end

    module SafetyMetrics
      WINDOWS = {
        actions:    60,
        failures:   300,
        successes:  300,
        confidence: 300
      }.freeze
      COUNTER_MUTEX = Mutex.new

      module_function

      def start
        stop
        return unless safety_enabled?

        init_windows
        register_prometheus_metrics
        subscribe_events
        refresh_prometheus_metrics
      end

      def stop
        @listeners&.each { |event, listener| Legion::Events.off(event, listener) if defined?(Legion::Events) }
        @listeners = {}
      end

      def init_windows
        @windows = WINDOWS.transform_values { |secs| SlidingWindow.new(secs) }
      end

      def subscribe_events
        return unless defined?(Legion::Events)

        @listeners = {}
        @listeners['ingress.received'] = Legion::Events.on('ingress.received') { |e| record_action(**e) }
        @listeners['task.failed'] = Legion::Events.on('task.failed') { |e| record_failure(**e) }
        @listeners['task.completed'] = Legion::Events.on('task.completed') { |e| record_success(**e) }
        @listeners['rbac.denied'] = Legion::Events.on('rbac.denied') { |e| record_escalation(**e) }
        @listeners['governance.consent_violation'] = Legion::Events.on('governance.consent_violation') { |e| record_governance(**e) }
        @listeners['privatecore.probe_detected'] = Legion::Events.on('privatecore.probe_detected') { |e| record_probe(**e) }
        @listeners['synapse.confidence_update'] = Legion::Events.on('synapse.confidence_update') { |e| record_confidence(**e) }
      end

      def record_action(agent_id: 'unknown', **)
        @windows[:actions]&.push(agent: agent_id)
      end

      def record_failure(agent_id: 'unknown', **)
        @windows[:failures]&.push(agent: agent_id, type: :failure)
      end

      def record_success(agent_id: 'unknown', **)
        @windows[:successes]&.push(agent: agent_id, type: :success)
      end

      def record_escalation(agent_id: 'unknown', **) # rubocop:disable Lint/UnusedMethodArgument
        COUNTER_MUTEX.synchronize { @escalation_count = (@escalation_count || 0) + 1 }
      end

      def record_governance(**)
        COUNTER_MUTEX.synchronize { @governance_count = (@governance_count || 0) + 1 }
      end

      def record_probe(**)
        COUNTER_MUTEX.synchronize { @probe_count = (@probe_count || 0) + 1 }
      end

      def record_confidence(agent_id: 'unknown', delta: 0.0, **)
        @windows[:confidence]&.push(agent: agent_id, delta: delta)
      end

      def actions_per_minute(agent_id)
        @windows[:actions]&.count_for(agent: agent_id) || 0
      end

      def tool_failure_ratio(agent_id)
        fails = @windows[:failures]&.count_for(agent: agent_id) || 0
        successes = @windows[:successes]&.count_for(agent: agent_id) || 0
        total = fails + successes
        total.zero? ? 0.0 : fails.to_f / total
      end

      def confidence_drift(agent_id)
        entries = @windows[:confidence]&.entries_matching(agent: agent_id) || []
        return 0.0 if entries.empty?

        entries.sum { |e| e[:delta] || 0.0 } / entries.size
      end

      def scope_escalation_total
        COUNTER_MUTEX.synchronize { @escalation_count || 0 }
      end

      def governance_override_total
        COUNTER_MUTEX.synchronize { @governance_count || 0 }
      end

      def probe_detection_total
        COUNTER_MUTEX.synchronize { @probe_count || 0 }
      end

      def safety_enabled?
        Legion::Settings.dig(:telemetry, :safety, :enabled)
      rescue StandardError => e
        Legion::Logging.debug "SafetyMetrics#safety_enabled? failed: #{e.message}" if defined?(Legion::Logging)
        false
      end

      def register_prometheus_metrics
        return unless defined?(Legion::Metrics) && Legion::Metrics.respond_to?(:registry)

        registry = Legion::Metrics.registry
        COUNTER_MUTEX.synchronize do
          unless registry
            @prometheus_metrics = nil
            @prometheus_registry = nil
            @prometheus_escalations = 0
            @prometheus_governance = 0
            @prometheus_probes = 0
            return
          end
          return if @prometheus_registry.equal?(registry)

          @prometheus_metrics = {
            actions:     registry.gauge(:legion_safety_actions_per_minute,
                                        docstring: 'Runner invocations per agent per minute', labels: [:agent_id]),
            failures:    registry.gauge(:legion_safety_tool_failure_ratio,
                                        docstring: 'Tool failure percentage over 5m window', labels: [:agent_id]),
            confidence:  registry.gauge(:legion_safety_confidence_drift,
                                        docstring: 'Rate of confidence decrease across synapses', labels: [:agent_id]),
            escalations: registry.counter(:legion_safety_scope_escalation_total, docstring: 'Denied access attempts'),
            governance:  registry.counter(:legion_safety_governance_override_total,
                                          docstring: 'Governance constraint violations'),
            probes:      registry.counter(:legion_safety_probe_detection_total,
                                          docstring: 'Detected prompt injection probes')
          }
          @prometheus_registry = registry
          @prometheus_agents = []
          @prometheus_escalations = 0
          @prometheus_governance = 0
          @prometheus_probes = 0
        end
      rescue StandardError => e
        Legion::Logging.debug "SafetyMetrics#register_prometheus_metrics failed: #{e.message}" if defined?(Legion::Logging)
        nil
      end

      def refresh_prometheus_metrics
        agents = safety_agents
        COUNTER_MUTEX.synchronize do
          return unless @prometheus_metrics

          (agents | (@prometheus_agents || [])).each do |agent_id|
            @prometheus_metrics[:actions].set(actions_per_minute(agent_id), labels: { agent_id: agent_id })
            @prometheus_metrics[:failures].set(tool_failure_ratio(agent_id), labels: { agent_id: agent_id })
            @prometheus_metrics[:confidence].set(confidence_drift(agent_id), labels: { agent_id: agent_id })
          end
          @prometheus_agents = agents
          escalations = @escalation_count || 0
          governance = @governance_count || 0
          probes = @probe_count || 0
          @prometheus_metrics[:escalations].increment(by: escalations - (@prometheus_escalations || 0))
          @prometheus_metrics[:governance].increment(by: governance - (@prometheus_governance || 0))
          @prometheus_metrics[:probes].increment(by: probes - (@prometheus_probes || 0))
          @prometheus_escalations = escalations
          @prometheus_governance = governance
          @prometheus_probes = probes
        end
      rescue StandardError => e
        Legion::Logging.debug "SafetyMetrics#refresh_prometheus_metrics failed: #{e.message}" if defined?(Legion::Logging)
        nil
      end

      def safety_agents
        @windows.values.flat_map(&:entries_matching).filter_map { |entry| entry[:agent] }.uniq
      end
    end
  end
end
