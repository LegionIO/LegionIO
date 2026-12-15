# frozen_string_literal: true

require 'legion/cli/command'
require 'legion/logging'
require 'legion/settings'

require 'thor'

module Legion
  module CLI
    class ConnectCommand < Legion::CLI::Command
      include Legion::Logging::Helper

      namespace :connect

      def self.exit_on_failure?
        true
      end

      class_option :json, type: :boolean, desc: 'Output as JSON'
      class_option :no_color, type: :boolean, desc: 'Disable color output'

      PROVIDERS = %w[microsoft github google].freeze
      STATE_COLORS = { 'connected' => :green, 'revoked' => :red, 'not connected' => :yellow }.freeze
      CHATGPT_RESULT_FIELDS = %i[instance auth_mode status account_id workspace_id expires_at].freeze
      CHATGPT_STATUSES = %w[missing authenticated expired_refreshable reauth_required].freeze
      CHATGPT_EXTENSION = 'legion/extensions/llm/openai'

      desc 'microsoft', 'Connect a Microsoft account (OAuth2 delegated auth)'
      method_option :tenant_id,  type: :string, desc: 'Azure tenant ID'
      method_option :client_id,  type: :string, desc: 'Application client ID'
      method_option :scope,      type: :string, default: 'Calendars.Read OnlineMeetings.Read',
                                 desc: 'OAuth2 scopes (space-separated)'
      method_option :no_browser, type: :boolean, default: false, desc: 'Print URL instead of launching browser'
      def microsoft
        say 'Delegating to Teams OAuth2 browser auth...', :blue
        forwarded = ['teams']
        forwarded += ['--tenant_id', options[:tenant_id]] if options[:tenant_id]
        forwarded += ['--client_id', options[:client_id]] if options[:client_id]
        forwarded += ['--scopes', options[:scope]] if options[:scope]
        Legion::CLI::Auth.start(forwarded, _shared_configuration)
      end

      desc 'github', 'Connect a GitHub account (OAuth2 device flow)'
      method_option :client_id, type: :string, desc: 'GitHub OAuth App client ID'
      def github
        say 'GitHub connection not yet implemented.', :yellow
      end

      desc 'chatgpt --instance NAME', 'Sign in to ChatGPT on this host and OS account'
      method_option :instance, type: :string, desc: 'Required OpenAI instance name'
      method_option :device, type: :boolean, default: false, desc: 'Display device instructions for this credential-owning host'
      def chatgpt
        with_chatgpt_auth do |auth, instance|
          cli_error_output.puts 'Credentials belong to this host and OS account; this does not sign in a remote daemon.'
          result = auth.login(instance: instance, device: !!options[:device]) do |progress|
            chatgpt_progress(progress: progress)
          end
          chatgpt_result(result: result)
          chatgpt_failure(message: 'ChatGPT login did not authenticate; sign in again.') unless result[:status] == 'authenticated'
        end
      end

      desc 'status', 'Show connection status for all providers'
      method_option :provider, type: :string, enum: ['chatgpt'], desc: 'Read cached ChatGPT credential status instead'
      method_option :instance, type: :string, desc: 'Required OpenAI instance name for ChatGPT'
      def status
        return chatgpt_status if options[:provider] == 'chatgpt'

        require 'legion/auth/token_manager'

        PROVIDERS.each do |provider|
          state = provider_state(provider)
          say "  #{provider}: #{state}", STATE_COLORS.fetch(state, :yellow)
        end
      end

      desc 'disconnect PROVIDER', 'Disconnect a provider account'
      method_option :instance, type: :string, desc: 'Required OpenAI instance name for ChatGPT'
      def disconnect(provider)
        return chatgpt_logout if provider == 'chatgpt'

        unless PROVIDERS.include?(provider)
          say "Unknown provider: #{provider}. Valid: #{PROVIDERS.join(', ')}", :red
          return
        end

        say "Disconnected #{provider} account.", :green
      end

      no_commands do
        def with_chatgpt_auth
          instance = options[:instance]
          chatgpt_failure(message: 'ChatGPT requires an explicit nonempty --instance NAME.') unless instance.is_a?(String) && !instance.strip.empty?

          yield chatgpt_auth, instance
        rescue Interrupt
          handle_exception(Interrupt.new('ChatGPT authentication cancelled.'), level: :warn, operation: :chatgpt_auth)
          chatgpt_failure(message: 'ChatGPT authentication cancelled.', status: 130)
        rescue StandardError => e
          message = if defined?(Legion::Extensions::Llm::Openai::Chatgpt::Error) &&
                       e.is_a?(Legion::Extensions::Llm::Openai::Chatgpt::Error)
                      "ChatGPT #{e.kind}: #{e.message}"
                    else
                      'ChatGPT operation failed unexpectedly; check the local installation and credential storage, then retry.'
                    end
          # OAuth failures can retain token-bearing causes; never send the original exception to a logger.
          handle_exception(StandardError.new(message), level: :error, operation: :chatgpt_auth, error_class: e.class.name)
          chatgpt_failure(message: message)
        end

        def chatgpt_auth
          require 'legion/extensions/helpers/lex'
          require CHATGPT_EXTENSION
          if defined?(Legion::Extensions::Llm::Openai::Chatgpt::Auth)
            auth = Legion::Extensions::Llm::Openai::Chatgpt::Auth
            return auth if %i[login status logout].all? { |method| auth.respond_to?(method) }
          end

          chatgpt_failure(message: 'Installed lex-llm-openai lacks the ChatGPT Auth facade; update it to a compatible release.')
        rescue LoadError => e
          message = if e.respond_to?(:path) && e.path == CHATGPT_EXTENSION
                      'ChatGPT requires lex-llm-openai with native Auth support; install or update it in this Legion bundle.'
                    else
                      'ChatGPT could not load a provider dependency; repair the lex-llm-openai bundle and retry.'
                    end
          handle_exception(LoadError.new(message), level: :error, operation: :chatgpt_load)
          chatgpt_failure(message: message)
        end

        def chatgpt_progress(progress:)
          return unless progress[:status] == 'authorization_required'

          if progress[:authorization_url]
            cli_error_output.puts "Open this URL in your browser to authorize ChatGPT:\n#{progress[:authorization_url]}"
          elsif progress[:verification_uri] && progress[:user_code]
            cli_error_output.puts "Open #{progress[:verification_uri]} in a browser and enter code: #{progress[:user_code]}"
          end
          cli_error_output.flush
        end

        def chatgpt_result(result:)
          unless result.is_a?(Hash) && CHATGPT_STATUSES.include?(result[:status])
            chatgpt_failure(message: 'ChatGPT returned an unsupported credential status; update lex-llm-openai and retry.')
          end

          formatter.detail(result.slice(*CHATGPT_RESULT_FIELDS))
        end

        def chatgpt_status
          with_chatgpt_auth do |auth, instance|
            result = auth.status(instance: instance)
            cli_error_output.puts 'Cached ChatGPT credential status only; no refresh or live model readiness check.'
            chatgpt_result(result: result)
            case result[:status]
            when 'missing'
              chatgpt_failure(message: 'No stored ChatGPT login for this instance; sign in with connect chatgpt --instance NAME.')
            when 'reauth_required'
              chatgpt_failure(message: 'ChatGPT requires a new login; sign in with connect chatgpt --instance NAME.')
            end
          end
        end

        def chatgpt_logout
          with_chatgpt_auth do |auth, instance|
            previous = auth.status(instance: instance)
            result = auth.logout(instance: instance)
            chatgpt_result(result: result)
            chatgpt_failure(message: 'No stored ChatGPT login for this instance; pending local logins were cancelled.') if previous[:status] == 'missing'
            chatgpt_failure(message: 'ChatGPT local logout did not complete; retry disconnect.') unless result[:status] == 'missing'

            cli_error_output.puts 'Removed the local ChatGPT login and cancelled pending local logins; external sessions were not revoked.'
          end
        end

        def chatgpt_failure(message:, status: 1)
          cli_error_output.puts message
          exit(status)
        end
      end

      no_commands do
        # Microsoft delegated login writes tokens via the Entra TokenManager
        # (vault/local/memory), not the legacy Legion::Auth secret store — so
        # status for :microsoft must consult the Entra store to avoid always
        # reporting 'not connected' after a successful Teams/delegated login.
        def provider_state(provider)
          return microsoft_state if provider == 'microsoft'

          manager = Legion::Auth::TokenManager.new(provider: provider.to_sym)
          return 'connected' if manager.token_valid?
          return 'revoked' if manager.revoked?

          'not connected'
        end

        def microsoft_state
          return 'not connected' unless defined?(Legion::Extensions::Identity::Entra::Helpers::TokenManager)

          tm = Legion::Extensions::Identity::Entra::Helpers::TokenManager
          data = tm.token_data(:delegated, refresh: false)
          data && !tm.expired?(data) ? 'connected' : 'not connected'
        rescue StandardError
          'not connected'
        end
      end
    end
  end
end
