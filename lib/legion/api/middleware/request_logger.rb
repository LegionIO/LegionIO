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
        INFERENCE_ALIAS = '/api/llm/inference'

        def self.private_scope(path:, request_method: nil, **)
          # Sinatra also recognizes percent-encoded route segments. Never log the decoded request itself.
          path = Rack::Utils.unescape_path(path) if request_method && path.to_s.include?('%')
          family = PRIVATE_PATHS.find { |prefix| path == prefix || path.to_s.start_with?("#{prefix}/") }
          return family unless family && request_method && path.ascii_only?
          return family if family == '/api/auth'

          # Request-start precedes Sinatra's inference alias rewrite. Preserve the incoming prefix.
          prefix = path.start_with?("#{INFERENCE_ALIAS}/v1/") ? INFERENCE_ALIAS : ''
          endpoint = path.delete_prefix(prefix)
          root = prefix.empty? ? "#{family}/" : '/v1/'
          template, = Legion::API.routes.fetch(request_method, []).find do |pattern, *|
            pattern.is_a?(Mustermann::Sinatra) && pattern.to_s.start_with?(root) && pattern.match(endpoint)
          end
          # Passthrough model IDs can be registered as literal paths, including embedded slashes.
          return "#{prefix}/v1/models/:id" if template.to_s.start_with?('/v1/models/')

          template ? "#{prefix}#{template}" : family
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
          scope = self.class.private_scope(path: env['PATH_INFO'], request_method: env['REQUEST_METHOD'])
          method_path = "#{env['REQUEST_METHOD']} #{scope || env['PATH_INFO']}"
          client_info = scope ? '' : " #{build_client_info(env)}"
          log.info "[api][request-start] #{method_path}#{client_info}"
          status, headers, body = @app.call(env)
          duration = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start) * 1000).round(2)

          level = duration > 5000 ? :warn : :info
          log.public_send(level, "[api] #{method_path} #{status} #{duration}ms#{client_info}")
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
