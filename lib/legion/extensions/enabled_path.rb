# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Extensions
    class << self
      include Legion::Logging::Helper

      def enabled_path?(settings_path:, **)
        config = Legion::Settings[:extensions]
        Array(settings_path).each do |segment|
          break unless config.is_a?(Hash)

          config = config[segment.to_sym]
          return false if config == false || (config.is_a?(Hash) && config.key?(:enabled) && config[:enabled] != true)
        end
        true
      end
    end
  end
end
