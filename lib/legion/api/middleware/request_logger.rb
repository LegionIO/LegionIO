# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging/helper'

module Legion
  class API < Sinatra::Base
    module Middleware
      class RequestLogger
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        PRIVATE_PATHS = %w[/api/auth /api/channels /api/coldstart /api/gaia /api/llm /v1].freeze

        # Report only the endpoint family on private surfaces. Paths, headers
        # and queries can all contain personal names, record IDs or tokens.
        def self.private_scope(path:, **)
          Legion::API::Middleware::RequestLogger::PRIVATE_PATHS.find { |prefix| path == prefix || path.to_s.start_with?("#{prefix}/") }
        end

        def initialize(app)
          @app = app
        end

        # Rack dispatches a single positional environment to each middleware.
        def call(env, **)
          log_request(env: env)
        end

        private

        def log_request(env:)
          start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          scope = self.class.private_scope(path: env['PATH_INFO'])
          method_path = "#{env['REQUEST_METHOD']} #{scope || env['PATH_INFO']}"
          client_info = scope ? 'private' : build_client_info(env)
          log.info "[api][request-start] #{method_path} #{client_info}"
          status, headers, body = @app.call(env)
          duration = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start) * 1000).round(2)

          level = duration > 5000 ? :warn : :info
          log.public_send(level, "[api] #{method_path} #{status} #{duration}ms #{client_info}")
          [status, headers, body]
        rescue StandardError => e
          duration = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start) * 1000).round(2)
          failure = Legion::Exception::PrivateError.isolate(error: e, message: 'Private request failed', sensitive: !scope.nil?) do |report|
            handle_exception(report, level: :error, operation: :api_request, handled: false,
                                     method_path: method_path, status: 500, duration_ms: duration, error_class: e.class.name)
          end
          raise failure, cause: nil if scope

          raise
        end

        def build_client_info(env)
          ip = env['HTTP_X_FORWARDED_FOR'] || env['REMOTE_ADDR'] || '-'
          ua = env['HTTP_USER_AGENT'] || '-'
          origin = env['HTTP_ORIGIN'] || '-'
          referer = env['HTTP_REFERER'] || '-'
          auth = env['HTTP_AUTHORIZATION'] ? 'Bearer(present)' : 'none'
          content_type = env['CONTENT_TYPE'] || '-'
          content_length = env['CONTENT_LENGTH'] || '-'
          query = env['QUERY_STRING'] && env['QUERY_STRING'].empty? ? nil : env['QUERY_STRING']

          parts = [
            "ip=#{ip}",
            "ua=#{ua}",
            "origin=#{origin}",
            "referer=#{referer}",
            "auth=#{auth}",
            "content_type=#{content_type}",
            "content_length=#{content_length}"
          ]
          parts << "query=#{query}" if query
          parts.join(' ')
        end
      end
    end
  end
end
