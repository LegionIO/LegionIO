# frozen_string_literal: true

require 'legion/extensions/actors/base'
require 'legion/extensions/actors/fingerprint'
require 'legion/extensions/actors/dsl'
require 'legion/extensions/actors/timed'
require 'time'

module Legion
  module Extensions
    module Actors
      class Poll
        extend Legion::Extensions::Actors::Dsl
        include Legion::Extensions::Actors::Base
        include Legion::Extensions::Actors::Fingerprint
        include Legion::Extensions::Actors::Timed

        define_dsl_accessor :time, default: 9
        define_dsl_accessor :timeout, default: 5
        define_dsl_accessor :run_now, default: true
        define_dsl_accessor :int_percentage_normalize, default: 0.00

        def initialize(**)
          start_timer { skip_or_run { poll_cycle } }
        end

        def poll_cycle
          t1 = Time.now
          log.debug "Running #{self.class}"
          old_result = cache_get(cache_name)
          log.debug "Cached value for #{self.class}: #{old_result}"
          results = Legion::JSON.load(Legion::JSON.dump(manual))
          cache_set(cache_name, results, ttl: time * 2)

          unless old_result.nil?
            results[:diff] = Hashdiff.diff(results, old_result, numeric_tolerance: 0.0, array_path: false) do |_path, obj1, obj2|
              if int_percentage_normalize.positive? && obj1.is_a?(Integer) && obj2.is_a?(Integer)
                obj1.between?(obj2 * (1 - int_percentage_normalize), obj2 * (1 + int_percentage_normalize))
              end
            end
            results[:changed] = results[:diff].any?

            log.info results[:diff] if results[:changed]
            Legion::Transport::Messages::CheckSubtask.new(runner_class: runner_class.to_s,
                                                          function:     runner_function,
                                                          result:       results,
                                                          type:         'poll_result',
                                                          polling:      true).publish
          end

          sleep_time = 1 - (Time.now - t1)
          sleep(sleep_time) if sleep_time.positive?
          log.debug("#{self.class} result: #{results}")
          results
        end

        def cache_name
          "#{lex_name}_#{runner_name}"
        end

        def int_percentage_normalize
          0.00
        end

        def run_now?
          run_now
        end

        def action(_payload = nil, **)
          log.warn 'An extension is using the default block from Legion::Extensions::Runners::Poll'
        end
      end
    end
  end
end
