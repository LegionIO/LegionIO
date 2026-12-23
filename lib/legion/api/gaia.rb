# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  class API < Sinatra::Base
    module Routes
      module Gaia
        extend Legion::Logging::Helper

        # The real gem owns all private reads and authenticated inboxes.
        # These public fallbacks may be installed before its routes load.
        def self.registered(app, **)
          register_status_route(app: app)
          register_channels_route(app: app)
          register_buffer_route(app: app)
          register_sessions_route(app: app)
        end

        def self.register_status_route(host = nil, app: host, **)
          app.get '/api/gaia/status' do
            if gaia_available?
              json_response(Legion::Gaia.status)
            else
              json_response({ started: false }, status_code: 503)
            end
          end
        end

        def self.register_channels_route(host = nil, app: host, **)
          app.helpers Legion::API::Routes::Gaia::GaiaHelpers

          app.get '/api/gaia/channels' do
            halt 503, json_error('gaia_unavailable', 'gaia is not started', status_code: 503) unless gaia_available?

            registry = Legion::Gaia.channel_registry
            return json_response({ channels: [] }) unless registry

            channels = registry.active_channels.map do |ch_id|
              adapter = registry.adapter_for(ch_id)
              build_channel_info(ch_id, adapter)
            end

            json_response({ channels: channels, count: channels.size })
          end
        end

        def self.register_buffer_route(host = nil, app: host, **)
          app.get '/api/gaia/buffer' do
            halt 503, json_error('gaia_unavailable', 'gaia is not started', status_code: 503) unless gaia_available?

            buffer = Legion::Gaia.sensory_buffer
            json_response({
                            depth:    buffer&.size || 0,
                            empty:    buffer.nil? || buffer.empty?,
                            max_size: gaia_buffer_max_size
                          })
          end
        end

        def self.register_sessions_route(host = nil, app: host, **)
          app.get '/api/gaia/sessions' do
            halt 503, json_error('gaia_unavailable', 'gaia is not started', status_code: 503) unless gaia_available?

            store = Legion::Gaia.session_store
            json_response({
                            count:  store&.size || 0,
                            active: gaia_available?
                          })
          end
        end

        module GaiaHelpers
          include Legion::Logging::Helper

          def gaia_available?
            defined?(Legion::Gaia) && Legion::Gaia.respond_to?(:started?) && Legion::Gaia.started?
          end

          def gaia_buffer_max_size
            return nil unless defined?(Legion::Gaia::SensoryBuffer)

            Legion::Gaia::SensoryBuffer::MAX_BUFFER_SIZE
          rescue NameError
            nil
          end

          def build_channel_info(channel_id, adapter)
            info = { id: channel_id, started: adapter&.started? || false }
            info[:capabilities] = adapter.capabilities if adapter.respond_to?(:capabilities)
            info[:type] = adapter.class.name.split('::').last if adapter
            info
          end
        end
      end
    end
  end
end
