# frozen_string_literal: true

module Legion
  module SpecSupport
    module SimpleCovExitDiagnostics
      def previous_error?(error_exit_status)
        report_previous_exit(error_exit_status)
        super
      end

      private

      def report_previous_exit(error_exit_status)
        return unless error_exit_status && error_exit_status != 0

        exception = instance_variable_get(:@exit_exception)
        return unless exception

        frame = exception.backtrace&.first
        warn "[SimpleCov] prior exit class=#{exception.class} status=#{error_exit_status} frame=#{frame}"
      end
    end
  end
end
