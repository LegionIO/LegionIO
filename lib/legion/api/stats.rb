# frozen_string_literal: true

module Legion
  class API < Sinatra::Base
    module Routes
      module Stats
        extend Legion::Logging::Helper

        def self.registered(app)
          app.get '/api/stats' do
            result = {}
            result[:extensions]  = Routes::Stats.collect_extensions
            result[:mind_growth] = Routes::Stats.collect_mind_growth
            result[:gaia]        = Routes::Stats.collect_gaia
            result[:transport]   = Routes::Stats.collect_transport
            result[:cache]       = Routes::Stats.collect_cache
            result[:cache_local] = Routes::Stats.collect_cache_local
            result[:llm]         = Routes::Stats.collect_llm
            result[:data]        = Routes::Stats.collect_data
            result[:data_local]  = Routes::Stats.collect_data_local
            result[:api]         = Routes::Stats.collect_api
            json_response(result)
          end
        end

        EXTENSION_TASK_IVARS = {
          discovered:   :@extensions,
          subscription: :@subscription_tasks,
          every:        :@timer_tasks,
          poll:         :@poll_tasks,
          once:         :@once_tasks,
          loop:         :@loop_tasks,
          actors:       :@running_instances
        }.freeze

        class << self
          def collect_extensions
            ext = Legion::Extensions
            {
              loaded:  ext.extension_handle_registry.loaded.count,
              running: ext.extension_handle_registry.running.count
            }.merge(EXTENSION_TASK_IVARS.transform_values { |ivar| ext.instance_variable_get(ivar)&.count || 0 })
          rescue StandardError => e
            { error: e.message }
          end

          # Observe the running extension only. No discovery, operator canary,
          # model dispatch or proposal payload belongs on this stats route.
          def collect_mind_growth
            return { available: false } unless defined?(Legion::Extensions::MindGrowth::Client)

            growth = Legion::Settings.dig(:extensions, :mind_growth)
            return { available: false } unless growth in { enabled: true, autonomous_build: true, canary: nil }

            enrollment = growth.dig(:local_verification, :enrollment)
            return { available: false } unless enrollment.is_a?(Hash) || growth.dig(:contract_preparation, :route)

            current = Legion::Extensions::MindGrowth::Client.new.growth_status
            status = current[:reactor]
            enrollment_status = current[:enrollment].slice(:status, :reason) if current[:enrollment].is_a?(Hash)
            unless status in { available: true, controller: Hash, trials: Array => trials }
              unavailable = { available: false }
              unavailable[:enrollment] = enrollment_status if enrollment_status && !enrollment_status.empty?
              return unavailable
            end

            observations = [status[:controller], *trials]
            report = { available: true, bound_trials: trials.size, reserved_trials: trials.count { |trial| trial[:reserved] == true },
                       reported_gains: observations.count { |row| row.dig(:gain, :reported) == true },
                       usage: observations.map { |row| growth_usage(row: row) } }
            report[:enrollment] = enrollment_status if enrollment_status && !enrollment_status.empty?
            waiting = status.dig(:scheduler, :waiting)
            report[:waiting] = { reason: waiting[:reason], awaiting_preparation: Array(waiting[:awaiting_preparation]).size } if waiting.is_a?(Hash)
            pairs = trials.filter_map { |trial| trial[:comparison] }
            unless pairs.empty?
              report[:comparisons] = { unassessed:     pairs.count { |pair| pair[:status] == 'unassessed' },
                                       changed_inputs: pairs.count { |pair| pair[:causal_input_change] == true } }
            end
            report
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :collect_mind_growth_stats)
            { available: false }
          end

          def growth_usage(row:)
            { requests: row.dig(:model_invocations, :count), observed_tokens: row.dig(:tokens, :observed_total_tokens),
              complete: row.dig(:tokens, :coverage_complete) == true, reserved: row[:reserved] == true }
          end
          private :growth_usage

          def collect_gaia
            return { started: false } unless defined?(Legion::Gaia) && Legion::Gaia.respond_to?(:started?) && Legion::Gaia.started?

            Legion::Gaia.status
          rescue StandardError => e
            { error: e.message }
          end

          def collect_transport
            conn = Legion::Transport::Connection
            connected = begin
              Legion::Settings[:transport][:connected]
            rescue StandardError
              false
            end
            connector = defined?(Legion::Transport::TYPE) ? Legion::Transport::TYPE.to_s : 'unknown'

            info = { connected: connected, connector: connector }

            session = conn.session
            if session.respond_to?(:open?) && session.open?
              info[:session_open] = true
              info[:channel_max] = session.channel_max if session.respond_to?(:channel_max)
              # Bunny tracks open channels in @channels hash
              channels = session.instance_variable_get(:@channels)
              info[:channels_open] = channels.is_a?(Hash) ? channels.count : nil
            else
              info[:session_open] = false
            end

            info[:build_session_open] = conn.build_session_open?
            info[:lite_mode] = conn.lite_mode?
            info
          rescue StandardError => e
            { error: e.message }
          end

          def collect_cache
            return { connected: false } unless defined?(Legion::Cache)

            info = { connected: Legion::Cache.connected? }
            info[:using_local]  = Legion::Cache.using_local? if Legion::Cache.respond_to?(:using_local?)
            info[:using_memory] = Legion::Cache.instance_variable_get(:@using_memory) == true
            info[:driver] = begin
              Legion::Settings[:cache][:driver]
            rescue StandardError
              nil
            end

            if Legion::Cache.connected? && Legion::Cache.respond_to?(:size)
              info[:pool_size] = begin
                Legion::Cache.size
              rescue StandardError
                nil
              end
              info[:pool_available] = begin
                Legion::Cache.available
              rescue StandardError
                nil
              end
            end
            info
          rescue StandardError => e
            { error: e.message }
          end

          def collect_cache_local
            return { connected: false } unless defined?(Legion::Cache::Local)

            info = { connected: Legion::Cache::Local.connected? }
            if Legion::Cache::Local.connected?
              info[:pool_size] = begin
                Legion::Cache::Local.size
              rescue StandardError
                nil
              end
              info[:pool_available] = begin
                Legion::Cache::Local.available
              rescue StandardError
                nil
              end
            end
            info
          rescue StandardError => e
            { error: e.message }
          end

          def collect_llm
            return { started: false } unless defined?(Legion::LLM) && Legion::LLM.started?

            info = { started: true }
            s = Legion::LLM.settings
            info[:default_model]    = s[:default_model]
            info[:default_provider] = s[:default_provider]
            info[:pipeline_enabled] = s[:pipeline_enabled] == true

            if defined?(Legion::LLM::Router) && defined?(Legion::LLM::Inventory)
              snapshot = Legion::LLM::Inventory.snapshot
              info[:routing_enabled] = true
              info[:provider_health] = Legion::LLM::Inventory.instances(snapshot: snapshot).each_with_object({}) do |instance, health|
                key = "#{instance[:provider_family]}/#{instance[:instance_id]}"
                health[key] = { availability: instance[:availability].to_s }
              end
            else
              info[:routing_enabled] = false
            end

            info
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'api.stats.collect_llm')
            { error: e.message }
          end

          def collect_data
            return { connected: false } unless defined?(Legion::Data) && Legion::Settings[:data][:connected]

            if Legion::Data.respond_to?(:stats)
              stats = Legion::Data.stats
              stats[:shared] || stats
            else
              { connected: true, adapter: begin
                Legion::Data::Connection.adapter
              rescue StandardError
                nil
              end }
            end
          rescue StandardError => e
            { error: e.message }
          end

          def collect_data_local
            return { connected: false } unless defined?(Legion::Data::Local) && Legion::Data::Local.connected?

            if Legion::Data::Local.respond_to?(:stats)
              Legion::Data::Local.stats
            else
              { connected: true }
            end
          rescue StandardError => e
            { error: e.message }
          end

          def collect_api
            port = Legion::Settings.dig(:api, :port) || Legion::Settings.dig(:http, :port) || 4567
            info = { port: port }

            # Puma thread pool stats if available
            puma_server = Puma::Server.current if defined?(Puma::Server) && Puma::Server.respond_to?(:current)
            if puma_server.respond_to?(:pool_capacity)
              info[:puma] = {
                pool_capacity: puma_server.pool_capacity,
                max_threads:   puma_server.max_threads,
                running:       puma_server.running,
                backlog:       puma_server.backlog
              }
            end

            info[:routes] = begin
              Legion::API.routes.values.flatten.count
            rescue StandardError
              nil
            end
            info
          rescue StandardError => e
            { error: e.message }
          end
        end
      end
    end
  end
end
