# frozen_string_literal: true

require 'securerandom'

module Legion
  module Context
    class SessionContext
      attr_reader :session_id, :user_id, :started_at, :metadata

      def initialize(session_id: nil, user_id: nil, metadata: {})
        @session_id = session_id || SecureRandom.uuid
        @user_id = user_id
        @started_at = Time.now
        @metadata = metadata
      end

      def to_h
        { session_id: session_id, user_id: user_id, started_at: started_at.iso8601 }
      end
    end

    class << self
      def current_session
        Thread.current[:legion_session_context]
      end

      def with_session(ctx)
        previous = Thread.current[:legion_session_context]
        Thread.current[:legion_session_context] = ctx
        yield
      ensure
        Thread.current[:legion_session_context] = previous
      end

      def session_metadata
        ctx = current_session
        return {} unless ctx

        ctx.to_h
      end

      def start_session(user_id: nil)
        ctx = SessionContext.new(user_id: user_id)
        Thread.current[:legion_session_context] = ctx
        Legion::Logging.debug "[Context] session started: #{ctx.session_id}"
        ctx
      end

      def end_session
        ctx = Thread.current[:legion_session_context]
        Legion::Logging.debug "[Context] session cleared: #{ctx&.session_id}"
        Thread.current[:legion_session_context] = nil
      end

      def current_task_context
        Thread.current[:legion_context]
      end

      def with_task_context(message)
        previous = Thread.current[:legion_context]
        # Trace identifiers describe the task. A verified execution claim stays with the host task context.
        Thread.current[:legion_context] = message.slice(
          :task_id, :parent_id, :master_id, :relationship_id, :function_id, :conversation_id, :chain_id, :function, :runner_class,
          :principal_id, :principal_type, :originating_principal_id, :originating_principal_type, :principal_source, :principal_authenticated,
          :operation_owner,
          :local_operation,
          :tenant_id, :worker_id, :correlation_id,
          :source, :deadline, :schedule_id, :occurrence_id, :definition_version, :attempt_id, :execution_token
        ).compact
        if message[:entry_binding] && defined?(Legion::Runner::Status)
          binding = Legion::Runner::Status.verified_entry_binding(task_context: message)
          Thread.current[:legion_context][:entry_binding] = binding if binding
        end
        yield
      ensure
        Thread.current[:legion_context] = previous
      end
    end
  end
end
