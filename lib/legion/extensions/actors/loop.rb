# frozen_string_literal: true

require 'legion/extensions/actors/base'
require 'legion/extensions/actors/callbacks'

module Legion
  module Extensions
    module Actors
      class Loop
        include Concurrent::Async
        include Legion::Extensions::Actors::Base
        include Legion::Extensions::Actors::Callbacks

        # Concurrent::Async installs the delegate after initialize returns.
        def self.new(**)
          super.tap { |actor| actor.async.run if actor.enabled? }
        end

        def initialize(**)
          @loop = true
        end

        def run(**)
          while @loop
            break unless with_callback { action }
          end
        end

        def action(**_opts)
          Legion::Logging.warn 'An extension is using the default action for a loop'
        end

        def cancel(**)
          stop_callbacks
          @loop = false
        end
      end
    end
  end
end
