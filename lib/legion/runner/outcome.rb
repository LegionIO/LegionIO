# frozen_string_literal: true

require 'legion/logging'

module Legion
  module Runner
    module Outcome
      FAILURE_HTTP_STATUSES = {
        'task.failed'    => 422,
        'failed'         => 422,
        'task.blocked'   => 403,
        'task.exception' => 500,
        'timeout'        => 504,
        'task.timeout'   => 504
      }.freeze

      class << self
        include Legion::Logging::Helper

        def status(result:, **)
          return 'task.completed' unless result.is_a?(Hash)

          status = result[:status]
          return status if FAILURE_HTTP_STATUSES.key?(status.to_s)
          return status if status.is_a?(Integer) && status.between?(100, 599) && !status.between?(200, 299)
          return 'task.failed' if result[:success] == false

          'task.completed'
        end

        def http_status(result:, success_status: 200, **)
          status = status(result: result)
          return success_status if status == 'task.completed'

          error_code = error_code(result: result)
          return error_code if error_code.is_a?(Integer) && error_code.between?(400, 599)
          return status if status.is_a?(Integer)

          FAILURE_HTTP_STATUSES.fetch(status.to_s)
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
