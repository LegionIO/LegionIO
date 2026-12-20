# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  class Service
    module Settings
      extend Legion::Logging::Helper

      def self.extensions(**)
        { shutdown_timeout: 15 }
      end
    end
  end
end
