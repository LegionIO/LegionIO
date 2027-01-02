# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/settings'
require 'legion/mcp/settings'
require 'legion/fleet/settings'

module Legion
  class Service
    module Settings
      extend Legion::Logging::Helper

      def self.extensions(**)
        {
          shutdown_timeout: 15,
          default_phase:    1,
          categories:       { identity: { type: :prefix, tier: 0, phase: 0 } }
        }
      end

      def self.transport(**)
        { subscription_pool_size: 16, subscription_prepare_timeout: 30, task_update_attempts: 3 }
      end
    end
  end
end

# CLI discovery can run before the daemon starts. The loader retains these
# host-owned defaults across reloads and merges each LEX's own settings.
Legion::Settings.get.load_module_settings(extensions: Legion::Service::Settings.extensions,
                                          transport:  Legion::Service::Settings.transport,
                                          fleet:      Legion::Fleet::Settings::FLEET_DEFAULTS.slice(:transport))
