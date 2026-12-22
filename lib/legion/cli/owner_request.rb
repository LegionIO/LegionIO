# frozen_string_literal: true

require 'legion/cli/connection'
require 'legion/cli/error'
require 'legion/json'
require 'legion/logging/helper'
require 'net/http'
require 'openssl'

module Legion
  module CLI
    module OwnerRequest
      include Legion::Logging::Helper

      private

      def owner_request(path:, payload: nil, delete: false, conflict: nil, **)
        host = options[:host]
        host = '127.0.0.1' if host == 'localhost'
        raise Legion::CLI::Error, 'Use --tls for remote GAIA credentials' unless options[:tls] || %w[127.0.0.1 ::1].include?(host)

        # Owner requests never follow redirects or inherit an HTTP proxy.
        http = Net::HTTP.new(host, options[:port], nil)
        http.use_ssl = options[:tls]
        http.open_timeout = 3
        http.read_timeout = 10
        request = if delete
                    Net::HTTP::Delete.new(path)
                  elsif payload
                    Net::HTTP::Post.new(path)
                  else
                    Net::HTTP::Get.new(path)
                  end
        if options[:identity_token_file]
          token = Legion::CLI::Connection.identity_token(path: options[:identity_token_file])
          request['Authorization'] = "Bearer #{token}"
        end
        request['Content-Type'] = 'application/json'
        yield if block_given?
        request.body = Legion::JSON.dump(payload) if payload
        response = http.request(request)
        raise Legion::CLI::Error, 'GAIA requires an authenticated human' if response.code == '401'
        raise Legion::CLI::Error, 'GAIA access denied. Check the permissions for this route.' if response.code == '403'
        raise Legion::CLI::Error, 'GAIA could not find this item for you' if response.code == '404'

        if response.code == '409'
          raise Legion::CLI::Error, conflict if conflict
          raise Legion::CLI::Error, 'Feedback was not recorded. Check the item and evidence ID.' if payload

          raise Legion::CLI::Error, 'No GAIA profile is available for this person.'
        end
        raise Legion::CLI::Error, "GAIA request failed (HTTP #{response.code})" unless response.code == '200'

        parsed = Legion::JSON.load(response.body)
        raise Legion::CLI::Error, 'Unexpected GAIA response' unless parsed.is_a?(Hash) && parsed[:data].is_a?(Hash)

        parsed[:data]
      rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError, SocketError
        raise Legion::CLI::Error, 'Could not reach the configured GAIA API', cause: nil
      rescue Legion::JSON::ParseError
        raise Legion::CLI::Error, 'Invalid GAIA response', cause: nil
      end
    end
  end
end
