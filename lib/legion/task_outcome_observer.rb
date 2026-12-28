# frozen_string_literal: true

require 'digest/sha2'
require 'legion/dispatch'
require 'legion/exception'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/apollo/helpers/gaia_state'

module Legion
  module TaskOutcomeObserver
    @listener_lock = Mutex.new
    @pending = {}

    class << self
      include Legion::Logging::Helper

      def remote_invocable?(**) = false

      def setup(**)
        @listener_lock.synchronize do
          detach
          return unless enabled?

          registration = @registration = {}
          %w[task.completed task.failed].each do |event|
            registration[event] = Legion::Events.on(event) do |payload|
              next unless @registration.equal?(registration)

              handle_outcome(payload, success: event == 'task.completed')
            end
          end
        end

        setup_llm_reflection_hook
        log.info '[TaskOutcomeObserver] wired to task.completed and task.failed'
      end

      def shutdown(**)
        @listener_lock.synchronize { detach }
      end

      def enabled?(**)
        config = Legion::Settings[:task_outcome_observer]
        !config.is_a?(Hash) || config.fetch(:enabled, true) == true
      end

      private

      def detach
        @registration&.each { |event, listener| Legion::Events.off(event, listener) }
        @registration = nil
      end

      def handle_outcome(payload, success:)
        return if private_outcome?(payload: payload)
        return unless observable_outcome?(payload)

        runner_class = outcome_value(payload, :runner_class).to_s
        function = outcome_value(payload, :function).to_s
        if defined?(Legion::Extensions::Agentic::Learning::OutcomeListener::Runners::OutcomeListener)
          return deliver_outcome(payload: payload, runner: runner_class, function: function, success: success)
        end

        # A filtered or disabled package must not fall back to the old
        # standalone publication path just because its runner was not loaded.
        return if Gem.loaded_specs.key?('lex-agentic-learning')

        domain = derive_domain(runner_class)

        record_learning(domain: domain, success: success)
        publish_lesson(runner: runner_class, function: function, success: success)
      rescue FrozenError
        raise
      rescue IOError, SystemCallError, RuntimeError => e
        Legion::Exception::PrivateError.isolate(error: e, message: 'Task observation failed') do |failure|
          handle_exception(failure, level: :warn, operation: :task_outcome, error_class: failure.error_class)
        end
      end

      def deliver_outcome(payload:, runner:, function:, success:, **)
        listener = Legion::Extensions::Agentic::Learning::OutcomeListener::Runners::OutcomeListener
        return if runner == listener.to_s
        return unless Legion::Extensions.extension_handle('lex-agentic-learning')&.dispatchable?

        config = Legion::Extensions::Agentic::Learning.settings
        policy = config[:outcome_listener]
        return if config[:enabled] == false || !policy.is_a?(Hash) || policy[:enabled] != true

        status = outcome_value(payload, :status).to_s
        status = success ? 'task.completed' : 'task.failed' if status.empty?
        return unless success ? status == 'task.completed' : %w[task.failed task.exception].include?(status)

        # A delivery can outlive its daemon. Scope the task to its database
        # and tenant, and distinguish retries and successful recoveries.
        data = Legion::Settings[:data]
        key = [data[:adapter].to_s, data[:creds]&.[](:database).to_s, outcome_value(payload, :tenant_id).to_s,
               outcome_value(payload, :task_id).to_s, runner, function, outcome_value(payload, :attempt_id).to_s, success]
        id = Digest::SHA256.hexdigest(Legion::JSON.dump(key))
        receipt = { runner_class: runner.dup.freeze, function: function.dup.freeze, status: status.dup.freeze,
                    source_agent: 'system:task_observer', message_id: id.freeze }
        reference = task_reference(key: key)
        if reference
          receipt[:task_reference] = reference
          code = outcome_value(payload, :outcome_code)
          receipt[:outcome_code] = code.dup.freeze if code.is_a?(String) && code.ascii_only? && code.match?(/\A[a-z][a-z0-9_]{0,63}\z/)
        end
        submit_outcome(listener: listener, receipt: receipt, limit: policy[:history_limit])
      end

      def task_reference(key:)
        id = key[3]
        attempt = key[6]
        return unless id.match?(/\A[1-9][0-9]{0,18}\z/) && attempt.ascii_only? && attempt.match?(/\A[A-Za-z0-9_.:-]{0,128}\z/)

        { task_id: id.to_i, attempt_id: attempt.dup.freeze,
          scope_sha256: Digest::SHA256.hexdigest(Legion::JSON.dump(key.first(3))).freeze }.freeze
      end

      # The LEX owns bounded delivery history across service reloads. Only
      # in-flight IDs are retained here, under the same admission limit.
      def submit_outcome(listener:, receipt:, limit:, **)
        id = receipt[:message_id]
        reserved = @listener_lock.synchronize do
          next false unless limit.is_a?(Integer) && @pending.size < limit && !@pending.key?(id)

          @pending[id] = true
        end
        return unless reserved

        queued = Legion::Dispatch.submit do
          Legion::Runner.run(runner_class: listener, function: :process_outcome, args: receipt, generate_task: false, check_subtask: false)
        ensure
          @listener_lock.synchronize { @pending.delete(id) }
        end
      ensure
        @listener_lock.synchronize { @pending.delete(id) } if reserved && !queued
      end

      # This observer only owns general technical learning. Keep private
      # tasks out of both its process-wide model and shared Apollo lessons.
      def private_outcome?(payload:, **)
        return true unless payload.is_a?(Hash)

        return true if Legion::Apollo::Helpers::GaiaState.restricted?(payload: payload)

        [payload, payload[:context], payload[:metadata], payload['context'], payload['metadata']].grep(Hash).any? do |row|
          outcome_value(row, :gaia_private) || outcome_value(row, :incognito) ||
            outcome_value(row, :source_channel).to_s.strip.casecmp?('gaia') ||
            %w[local private team].include?(outcome_value(row, :access_scope).to_s.strip.downcase)
        end
      end

      public :private_outcome?

      def derive_domain(runner_class)
        parts = runner_class.split('::')
        last = parts.last
        return 'unknown' unless last

        last.gsub(/([A-Z])/, '_\1').delete_prefix('_').downcase
      end

      def observable_outcome?(payload)
        !outcome_value(payload, :task_id).to_s.strip.empty? &&
          !outcome_value(payload, :runner_class).to_s.strip.empty? &&
          !outcome_value(payload, :function).to_s.strip.empty?
      end

      def outcome_value(payload, key)
        return unless payload.respond_to?(:[])

        payload[key] || payload[key.to_s]
      end

      def record_learning(domain:, success:)
        client = meta_learning_client
        return unless client

        domain_id = resolve_learning_domain_id(client, domain)
        return unless domain_id

        client.record_learning_episode(domain_id: domain_id, success: success)
      rescue StandardError => e
        Legion::Logging.warn "[TaskOutcomeObserver] record_learning failed: #{e.class}: #{e.message}"
      end

      def publish_lesson(runner:, function:, success:, **_opts)
        return unless defined?(Legion::Apollo) && Legion::Apollo.respond_to?(:ingest)

        outcome = success ? 'succeeded' : 'failed'
        domain = derive_domain(runner)

        Legion::Apollo.ingest(
          content:          "task #{runner}##{function} #{outcome}",
          tags:             ['task_outcome', outcome, domain],
          knowledge_domain: 'operational',
          source_agent:     'system:task_observer',
          is_inference:     false
        )
      rescue StandardError => e
        Legion::Logging.warn "[TaskOutcomeObserver] publish_lesson failed: #{e.class}: #{e.message}"
      end

      def setup_llm_reflection_hook
        return unless defined?(Legion::LLM)

        reflection_enabled = begin
          Legion::Settings.dig(:llm, :reflection, :enabled)
        rescue StandardError
          false
        end
        return unless reflection_enabled

        return unless defined?(Legion::LLM::Hooks::Reflection)

        Legion::LLM::Hooks::Reflection.install
        Legion::Logging.info '[TaskOutcomeObserver] LLM reflection hook auto-installed'
      rescue StandardError => e
        Legion::Logging.warn "[TaskOutcomeObserver] LLM reflection hook install failed: #{e.class}: #{e.message}"
      end

      def meta_learning_client
        return unless defined?(Legion::Extensions::Agentic::Learning::MetaLearning::Client)

        @meta_learning_client ||= Legion::Extensions::Agentic::Learning::MetaLearning::Client.new
      end

      def resolve_learning_domain_id(client, domain)
        domain_map = learning_domain_map
        return domain_map[domain] if domain_map.key?(domain)

        result = client.create_learning_domain(name: domain)
        return if result.is_a?(Hash) && result[:error]

        domain_id = result[:id]
        domain_map[domain] = domain_id if domain_id
        domain_id
      end

      def learning_domain_map
        @learning_domain_map ||= {}
      end
    end
  end
end
