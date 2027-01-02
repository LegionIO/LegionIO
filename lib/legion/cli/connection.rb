# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/cli/error'

module Legion
  module CLI
    # Lazy connection manager for CLI commands.
    # Only connects to the subsystems a command actually needs,
    # instead of booting the entire Legion::Service.
    module Connection
      MAX_TOKEN_BYTES = 16_384

      class << self
        include Legion::Logging::Helper

        attr_accessor :config_dir

        attr_writer :log_level

        def log_level
          @log_level || 'error'
        end

        # Read only the explicitly selected file. Do not cache the token on
        # the chat object or include it in request metadata or session history.
        def identity_token(path:, **)
          raise Legion::CLI::Error, 'Specify --identity-token-file with a human Legion JWT' if path.to_s.empty?

          File.open(File.expand_path(path), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
            stat = file.stat
            unless stat.file? && stat.owned? && stat.mode.nobits?(0o077)
              raise Legion::CLI::Error, 'Use an owner-only regular file for the Legion identity token'
            end

            raw = file.binmode.read(Legion::CLI::Connection::MAX_TOKEN_BYTES + 1).to_s
            token = raw.strip
            unless raw.bytesize <= Legion::CLI::Connection::MAX_TOKEN_BYTES && token.ascii_only? && token.match?(/\A[\w-]+\.[\w-]+\.[\w-]+\z/)
              raise Legion::CLI::Error, 'Expected a single Legion JWT in the identity token file'
            end

            token
          end
        rescue SystemCallError, IOError
          raise Legion::CLI::Error, 'Could not read the Legion identity token file', cause: nil
        end

        def ensure_logging
          return if @logging_ready

          require 'legion/logging'
          Legion::Logging.setup(log_level: log_level, level: log_level, trace: false)
          @logging_ready = true
        end

        def ensure_settings(resolve_secrets: true)
          return if @settings_ready

          ensure_logging
          require 'legion/settings'

          dir = resolve_config_dir
          Legion::Settings.load(config_dir: dir)
          Legion::Settings.resolve_secrets! if resolve_secrets && Legion::Settings.respond_to?(:resolve_secrets!)
          @settings_ready = true
        end

        def ensure_data
          return if @data_ready

          ensure_settings
          # Sequel's Data cache store can delete records in an after-commit
          # callback. Load the full public cache API before Data attaches it.
          ensure_cache
          require 'legion/data'
          Legion::Settings.merge_settings(:data, Legion::Data::Settings.default)
          Legion::Data.setup
          @data_ready = true
        rescue LoadError
          raise CLI::Error, 'legion-data gem is not installed (gem install legion-data)'
        rescue CLI::Error
          raise
        rescue StandardError => e
          raise CLI::Error, "database connection failed: #{e.message}"
        end

        # Use an existing deployment without running migrations or opening
        # its private local store. Leave a caller-owned connection open.
        def with_shared_data(read_only:, **)
          ensure_settings
          require 'legion/data'

          opened = !Legion::Data.connected?
          overrides = { dev_fallback: false }
          overrides[:readonly] = true if read_only
          Legion::Settings.with_overlay(data: overrides) do
            Legion::Data::Connection.setup if opened
            Legion::Data::Models.load
            yield
          ensure
            Legion::Data::Connection.shutdown if opened
          end
        end

        def ensure_transport
          return if @transport_ready

          ensure_settings
          require 'legion/transport'
          Legion::Settings.merge_settings('transport', Legion::Transport::Settings.default)
          Legion::Transport::Connection.setup
          @transport_ready = true
        rescue LoadError
          raise CLI::Error, 'legion-transport gem is not installed (gem install legion-transport)'
        rescue StandardError => e
          raise CLI::Error, "transport connection failed: #{e.message}"
        end

        def ensure_crypt
          return if @crypt_ready

          ensure_settings
          require 'legion/crypt'
          Legion::Crypt.start
          # Re-resolve now that LeaseManager is available for lease:// URIs
          Legion::Settings.resolve_secrets! if Legion::Settings.respond_to?(:resolve_secrets!)
          @crypt_ready = true
        rescue LoadError
          raise CLI::Error, 'legion-crypt gem is not installed (gem install legion-crypt)'
        rescue StandardError => e
          raise CLI::Error, "crypt initialization failed: #{e.message}"
        end

        def ensure_cache
          return if @cache_ready

          ensure_settings
          require 'legion/cache'
          @cache_ready = true
        rescue LoadError
          raise CLI::Error, 'legion-cache gem is not installed (gem install legion-cache)'
        end

        def ensure_knowledge
          return if @knowledge_ready

          ensure_settings
          spec = Gem::Specification.find_by_name('lex-knowledge')
          require "#{spec.gem_dir}/lib/legion/extensions/knowledge"
          @knowledge_ready = true
        rescue Gem::MissingSpecError
          raise CLI::Error, 'lex-knowledge gem is not installed (gem install lex-knowledge)'
        end

        def ensure_llm
          return if @llm_ready

          ensure_settings
          require 'legion/llm'
          Legion::Settings.merge_settings(:llm, Legion::LLM::Settings.default)
          Legion::LLM.start
          @llm_ready = true
        rescue LoadError
          raise CLI::Error, 'legion-llm gem is not installed (gem install legion-llm)'
        rescue StandardError => e
          raise CLI::Error, "LLM initialization failed: #{e.message}"
        end

        def settings?
          @settings_ready == true
        end

        def data?
          @data_ready == true
        end

        def transport?
          @transport_ready == true
        end

        def llm?
          @llm_ready == true
        end

        def shutdown
          Legion::LLM.shutdown if @llm_ready
          Legion::Transport::Connection.shutdown if @transport_ready
          Legion::Data.shutdown if @data_ready
          Legion::Cache.shutdown if @cache_ready
          Legion::Crypt.shutdown if @crypt_ready
        rescue StandardError => e
          Legion::Logging.warn("Connection#shutdown cleanup failed: #{e.message}")
        end

        private

        def resolve_config_dir
          if @config_dir.is_a?(String)
            stripped = @config_dir.strip
            unless stripped.empty?
              expanded = File.expand_path(stripped)
              return expanded if Dir.exist?(expanded)
            end
          end

          require 'legion/settings/loader' unless defined?(Legion::Settings::Loader)
          Legion::Settings::Loader.default_directories.each do |path|
            return path if Dir.exist?(path)
          end

          nil
        end
      end
    end
  end
end
