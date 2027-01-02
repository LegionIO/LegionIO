# frozen_string_literal: true

require 'legion/extensions/actors/base'
require 'legion/extensions/actors/fingerprint'
require 'legion/extensions/actors/dsl'
require 'legion/extensions/actors/timed'

module Legion
  module Extensions
    module Actors
      class Every
        extend Legion::Extensions::Actors::Dsl
        include Legion::Extensions::Actors::Base
        include Legion::Extensions::Actors::Fingerprint
        include Legion::Extensions::Actors::Timed

        define_dsl_accessor :time, default: 1
        define_dsl_accessor :timeout, default: 5
        define_dsl_accessor :run_now, default: false

        def initialize(**_opts)
          initial_delay = respond_to?(:delay) ? delay.to_f : 0
          start_timer(delay: initial_delay) do
            log.debug "[Every] tick: #{self.class}"
            skip_or_run { use_runner? ? runner : manual }
          end
        end

        def run_now?
          run_now
        end

        def action(**_opts)
          log.warn 'An extension is using the default block from Legion::Extensions::Runners::Every'
        end
      end
    end
  end
end
