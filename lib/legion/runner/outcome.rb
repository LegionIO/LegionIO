# frozen_string_literal: true

require 'legion/logging'
require 'legion/transport/task/protocol'

module Legion
  module Runner
    module Outcome
      # Canonical task statuses accepted by Legion::Transport (Protocol::STATUSES).
      # status() must only ever return one of these: TaskUpdate#validate rejects
      # anything else, and a rejection inside Status.update_rmq's retry loop
      # re-raised forever and hung the worker (#267).
      CANONICAL_STATUSES = Legion::Transport::Task::Protocol::STATUSES.values.freeze

      FAILURE_HTTP_STATUSES = {
        'task.failed'    => 422,
        'task.blocked'   => 403,
        'task.exception' => 500,
        'task.expired'   => 504
      }.freeze

      class << self
        include Legion::Logging::Helper

        # Classify a runner result into a canonical task status. Short status
        # strings and non-2xx integer codes are normalized; the original code
        # stays on the result for http_status.
        def status(result:, **)
          return 'task.completed' unless result.is_a?(Hash)

          status = result[:status]
          return 'task.expired' if %w[timeout task.timeout].include?(status.to_s)
          return 'task.failed'  if %w[failed task.failed].include?(status.to_s)
          return status         if CANONICAL_STATUSES.include?(status)
          return 'task.failed'  if status.is_a?(Integer) && status.between?(100, 599) && !status.between?(200, 299)
          return 'task.failed'  if result[:success] == false

          'task.completed'
        end

        def http_status(result:, success_status: 200, **)
          status = status(result: result)
          return success_status if status == 'task.completed'

          error_code = error_code(result: result)
          return error_code if error_code.is_a?(Integer) && error_code.between?(400, 599)

          raw = result[:status]
          return raw if raw.is_a?(Integer) && raw.between?(400, 599)

          FAILURE_HTTP_STATUSES.fetch(status.to_s, 422)
        end

        private

        def error_code(result:)
          return unless result.is_a?(Hash)

          direct_error = result[:error]
          nested_error = result[:result].is_a?(Hash) ? result[:result][:error] : nil
          error = direct_error.is_a?(Hash) ? direct_error : nested_error
          error[:code] if error.is_a?(Hash)
        end
      end
    end
  end
end
