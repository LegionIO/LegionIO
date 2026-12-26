# frozen_string_literal: true

require 'legion/cli/connection'
require 'legion/cli/error'
require 'legion/json'
require 'legion/identity/request'
require 'legion/logging/helper'
require 'net/http'
require 'openssl'

module Legion
  module CLI
    module OwnerRequest
      include Legion::Logging::Helper

      private

      # Keep JSON on stdout. Leave an embedding host's logger untouched.
      def prepare_output(**)
        return unless Legion::Logging.current_settings.empty?

        Legion::CLI::Connection.ensure_logging
        Legion::Logging.log.reopen($stderr) if json_output?
      end

      def select_owner_project!(http:, request:, name:, **)
        unless name.is_a?(String) && name.ascii_only? && Legion::Identity::Request::PROJECT_NAME.match?(name)
          raise Legion::CLI::Error, 'Use the project name configured on the daemon'
        end

        request['X-Legion-Project'] = name
        return if request.method == 'GET'

        # Older hosts ignore unknown headers. Confirm the scope before sending a change.
        probe = Net::HTTP::Head.new('/api/gaia/status')
        probe['Authorization'] = request['Authorization'] if request['Authorization']
        probe['X-Legion-Project'] = name
        check = http.request(probe)
        return if check.code == '200' && check['X-Legion-Project'] == name

        raise Legion::CLI::Error, 'The daemon did not confirm this project. No change was sent.'
      end

      def owner_request(path:, payload: nil, delete: false, conflict: nil, **expectations)
        host = options[:host]
        host = '127.0.0.1' if host == 'localhost'
        raise Legion::CLI::Error, 'Use --tls for remote GAIA credentials' unless options[:tls] || %w[127.0.0.1 ::1].include?(host)

        # Owner requests never follow redirects or inherit an HTTP proxy.
        http = Net::HTTP.new(host, options[:port], nil)
        http.use_ssl = options[:tls]
        http.open_timeout = [3, expectations[:remaining]].compact.min
        http.read_timeout = [10, expectations[:remaining]].compact.min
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
        selector = options[:project]
        select_owner_project!(http: http, request: request, name: selector) if selector
        request['Content-Type'] = 'application/json'
        yield if block_given?
        request.body = Legion::JSON.dump(payload) if payload
        response = http.request(request)
        owner_response(response:, payload:, conflict:, statuses: expectations[:statuses])
      rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError, SocketError
        raise Legion::CLI::Error, 'Could not reach the configured GAIA API', cause: nil
      end

      def owner_response(response:, payload:, conflict:, statuses:, **)
        raise Legion::CLI::Error, 'GAIA requires an authenticated human' if response.code == '401'
        raise Legion::CLI::Error, 'GAIA access denied. Check the permissions for this route.' if response.code == '403'
        raise Legion::CLI::Error, 'GAIA could not find this item for you' if response.code == '404'

        selector = options[:project]
        raise Legion::CLI::Error, 'The daemon did not confirm this project.' if selector && response['X-Legion-Project'] != selector

        if response.code == '409' && !statuses
          raise Legion::CLI::Error, conflict if conflict
          raise Legion::CLI::Error, 'Feedback was not recorded. Check the item and evidence ID.' if payload

          raise Legion::CLI::Error, 'No GAIA profile is available for this person.'
        end
        accepted = statuses ? statuses.key?(response.code) : response.code == '200'
        raise Legion::CLI::Error, "GAIA request failed (HTTP #{response.code})" unless accepted

        parsed = Legion::JSON.load(response.body)
        raise Legion::CLI::Error, 'Unexpected GAIA response' unless parsed.is_a?(Hash) && parsed[:data].is_a?(Hash)
        raise Legion::CLI::Error, "Unexpected GAIA response (HTTP #{response.code})" if statuses && statuses[response.code] != parsed[:data][:status]

        parsed[:data]
      rescue Legion::JSON::ParseError
        raise Legion::CLI::Error, 'Invalid GAIA response', cause: nil
      end
    end
  end
end
