# frozen_string_literal: true

require 'legion/extensions/actors/base'
require 'legion/extensions/actors/callbacks'
require 'legion/extensions/actors/dsl'

module Legion
  module Extensions
    module Actors
      class Once
        extend Legion::Extensions::Actors::Dsl
        include Legion::Extensions::Actors::Base
        include Legion::Extensions::Actors::Callbacks

        define_dsl_accessor :delay, default: 1.0

        def initialize(**)
          @tasks = []
          return unless enabled?

          if respond_to? :functions
            functions.each do
              function
              schedule_once
            end
          else
            schedule_once
          end
        end

        def delay
          1.0
        end

        def cancel(**)
          stop_callbacks
          @tasks.each(&:cancel)
        end

        private

        def schedule_once(**)
          @tasks << Concurrent::ScheduledTask.execute(delay) do
            with_callback { use_runner? ? runner : manual }
          end
        end
      end
    end
  end
end
