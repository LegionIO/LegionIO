# frozen_string_literal: true

require 'legion/exception'
require 'timeout'
require 'legion/logging'
require 'legion/settings'
require 'legion/identity'
require 'legion/process'
require 'legion/readiness'
require 'legion/mode'
require 'legion/process_role'
require 'legion/service/settings'
require 'legion/dispatch'
require 'legion/task_outcome_observer'
require 'legion/leader'
require 'legion/metrics'
require 'legion/identity/broker'
require 'legion/tools/registry'
require 'legion/tools/embedding_cache'

module Legion
  class Service
    include Legion::Logging::Helper

    class << self
      include Legion::Logging::Helper

      private

      def resolve_logger_settings
        raw_logging = Legion::Settings[:logging]
        raw_logging.is_a?(Hash) ? raw_logging : Legion::Logging::Settings.default
      end
    end

    def modules
      base = [Legion::Crypt, Legion::Transport, Legion::Cache, Legion::Data, Legion::Supervision]
      base << Legion::LLM if defined?(Legion::LLM)
      base << Legion::Gaia if defined?(Legion::Gaia)
      base.freeze
    end

    def initialize(transport: nil, cache: nil, data: nil, supervision: nil, extensions: nil, # rubocop:disable Metrics/CyclomaticComplexity,Metrics/ParameterLists,Metrics/PerceivedComplexity,Metrics/AbcSize
                   crypt: nil, api: nil, llm: nil, gaia: nil, log_level: nil, http_port: nil,
                   role: nil, **)
      role_opts = Legion::ProcessRole.resolve(role || Legion::ProcessRole.current)
      transport = role_opts[:transport] if transport.nil?
      cache = role_opts[:cache] if cache.nil?
      data = role_opts[:data] if data.nil?
      supervision = role_opts[:supervision] if supervision.nil?
      extensions = role_opts[:extensions] if extensions.nil?
      crypt = role_opts[:crypt] if crypt.nil?
      api = role_opts[:api] if api.nil?
      llm = role_opts[:llm] if llm.nil?
      gaia = role_opts[:gaia] if gaia.nil?
      @data_requested = data
      @gaia_requested = gaia
      @llm_requested = llm

      setup_logging(log_level: bootstrap_log_level(log_level))
      log.debug('Starting Legion::Service')
      setup_settings
      apply_cli_overrides(http_port: http_port)
      setup_compliance
      setup_local_mode
      reconfigure_logging(log_level)
      log.info("node name: #{Legion::Settings[:client][:name]}")

      if crypt
        require 'legion/crypt'
        Legion::Crypt.start
        @crypt_started = true
        Legion::Readiness.mark_ready(:crypt)
        setup_mtls_rotation
        # Phase 5: fetch short-lived bootstrap RMQ creds from Vault before transport connects.
        # Service is the authoritative gate (vault_connected? + dynamic_rmq_creds?).
        fetch_phase5_bootstrap_creds unless Legion::Mode.lite?
      end

      Legion::Settings.resolve_secrets!

      if transport
        setup_transport
        Legion::Readiness.mark_ready(:transport)
        setup_logging_transport
      end

      setup_dispatch

      setup_cache if cache

      if @data_requested
        setup_data
        setup_rbac
      else
        Legion::Readiness.mark_skipped(:data)
        Legion::Readiness.mark_skipped(:rbac)
      end
      setup_cluster if @data_requested

      require 'legion/api/default_settings'
      @api_enabled = api && Legion::Settings[:api][:enabled]
      setup_identity_before_llm(extensions: extensions, transport: transport)

      @llm_requested ? setup_llm : Legion::Readiness.mark_skipped(:llm)
      setup_apollo
      setup_gaia

      setup_telemetry
      setup_audit_archiver
      setup_safety_metrics
      setup_supervision if supervision

      if extensions
        load_extensions
        setup_generated_functions
      end

      # Re-run identity after full extension load so any providers with autobuild-time
      # registration can upgrade the pre-LLM identity.
      db_available = Legion::Settings[:data][:connected] == true
      setup_identity if transport || db_available || personal_gaia_listener?
      register_loaded_extensions(transport: transport, db_available: db_available) if extensions

      register_core_tools

      rediscover_gaia
      setup_memory_tracing

      Legion::Crypt.cs if crypt

      setup_alerts
      setup_metrics
      setup_task_outcome_observer

      prewarm_mcp

      setup_apm if @api_enabled
      setup_api if @api_enabled
      setup_network_watchdog
      Legion::Settings[:client][:ready] = true
      Legion::Events.emit('service.ready')
    end

    def prewarm_mcp(**)
      Thread.new do
        require 'legion/mcp'
        # Server.build populates the embedding index after registering its tools.
        Legion::MCP.server
      rescue FrozenError
        raise
      rescue LoadError, RuntimeError, SystemCallError, IOError => e
        Legion::Exception::PrivateError.isolate(error: e, message: 'MCP prewarm failed') do |failure|
          handle_exception(failure, level: :warn, operation: :prewarm_mcp, error_class: failure.error_class)
        end
      end
    end

    def setup_local_mode
      if lite_mode?
        log.info 'Starting in lite mode (zero infrastructure)'
        Legion::Settings.set_prop(:dev, true)
        require 'legion/transport/local'
        require 'legion/crypt/mock_vault'
        return
      end

      return unless local_mode?

      log.info 'Starting in local development mode'
      Legion::Settings.set_prop(:dev, true)

      require 'legion/transport/local'
      require 'legion/crypt/mock_vault'
    end

    def local_mode?
      ENV['LEGION_LOCAL'] == 'true' ||
        Legion::Settings[:local_mode] == true
    end

    def lite_mode?
      Legion::Mode.lite?
    end

    def setup_cache(**)
      require 'legion/cache'
      Legion::Cache.setup
      Legion::Readiness.mark_ready(:cache)
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue StandardError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'Shared cache unavailable') do |failure|
        handle_exception(failure, level: :warn, operation: :setup_cache, fallback: :cache_local, error_class: failure.error_class)
      end
      setup_local_cache
    end

    def setup_local_cache(**)
      # The core service starts the cache driver. Extension cache helpers
      # perform reads and writes only after this lifecycle step completes.
      return Legion::Readiness.mark_not_ready(:cache) unless Legion::Cache::Local.setup

      log.info 'Legion::Cache::Local connected (fallback)'
      Legion::Readiness.mark_ready(:cache)
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue StandardError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'Local cache unavailable') do |failure|
        handle_exception(failure, level: :warn, operation: :setup_local_cache, error_class: failure.error_class)
      end
      Legion::Readiness.mark_not_ready(:cache)
    end

    def setup_data(**)
      log.info 'Setting up Legion::Data'
      require 'legion/data'
      Legion::Settings.merge_settings(:data, Legion::Data::Settings.default)
      Legion::Data.setup
      Legion::Readiness.mark_ready(:data)
      log.info 'Legion::Data connected'
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue StandardError => e
      Legion::Readiness.mark_not_ready(:data)
      Legion::Exception::PrivateError.isolate(error: e, message: 'Shared data unavailable') do |failure|
        handle_exception(failure, level: :warn, operation: 'service.setup_data', error_class: failure.error_class)
      end
      setup_local_data_fallback if gaia_requested?
    end

    # A clean lite node may have no shared tables. The existing local SQLite
    # connection has its own migrations and does not need the shared catalog.
    def setup_local_data_fallback(**)
      local = Legion::Settings[:data][:local]
      return unless local.is_a?(Hash) && local[:enabled] == true
      return if Legion::Data::Local.connected?

      Legion::Data::Local.setup
      log.info 'Legion::Data::Local connected (fallback)'
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue StandardError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'Local data unavailable') do |failure|
        handle_exception(failure, level: :warn, operation: 'service.setup_local_data_fallback', error_class: failure.error_class)
      end
    end

    def setup_rbac
      require 'legion/rbac'
      Legion::Rbac.setup
      Legion::Readiness.mark_ready(:rbac)
      log.info 'Legion::Rbac loaded'
    rescue LoadError => e
      handle_exception(e, level: :debug, operation: 'service.setup_rbac', availability: 'missing')
      log.debug 'Legion::Rbac gem is not installed, starting without RBAC'
      Legion::Readiness.mark_skipped(:rbac)
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_rbac')
      Legion::Readiness.mark_skipped(:rbac)
    end

    def setup_cluster
      cluster_settings = Legion::Settings[:cluster]
      return unless cluster_settings.is_a?(Hash) && cluster_settings[:leader_election] == true

      require 'legion/cluster'
      return unless defined?(Legion::Cluster::Leader)

      @cluster_leader = Legion::Cluster::Leader.new
      @cluster_leader.start
      log.info('Cluster leader election started')
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_cluster')
    end

    def setup_settings(**)
      require 'legion/settings'
      require 'legion/gaia/settings' if @gaia_requested
      # Complete review defaults before actors can freeze an in-flight policy.
      require 'legion/mcp/settings'
      directories = Legion::Settings::Loader.default_directories
      existing = directories.select { |d| Dir.exist?(d) }
      log.info "Settings search directories: #{directories.inspect}"
      existing.each { |d| log.info "Settings: will load from #{d}" }
      # The loader reuses existing CLI settings unless a reload explicitly forces a refresh.
      Legion::Settings.load(config_dirs: existing)
      Legion::Identity::Resolver.sync_mesh_client!
      Legion::Settings.register_library(:gaia, Legion::Gaia::Settings.default) if @gaia_requested
      Legion::Readiness.mark_ready(:settings)
      log.info('Legion::Settings Loaded')
      self.class.log_privacy_mode_status
    end

    def setup_compliance
      require 'legion/compliance'
      Legion::Compliance.setup
    rescue LoadError => e
      handle_exception(e, level: :debug, operation: 'service.setup_compliance', availability: 'missing')
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_compliance')
    end

    def apply_cli_overrides(http_port: nil)
      return unless http_port

      Legion::Settings[:api] ||= {}
      Legion::Settings[:api][:port] = http_port
      log.info "CLI override: API port set to #{http_port}"
    end

    def setup_logging(log_level: 'info', **_opts)
      require 'legion/logging'
      Legion::Logging.setup(log_level: log_level, level: log_level, trace: true)
    end

    def reconfigure_logging(cli_level = nil)
      ls = Legion::Settings[:logging] || {}
      level = if cli_level.respond_to?(:empty?) && cli_level.empty?
                nil
              else
                cli_level
              end
      level ||= ls[:level] || 'info'

      Legion::Logging.setup(
        level:       level,
        format:      (ls[:format] || 'text').to_sym,
        log_file:    ls[:log_file],
        log_stdout:  ls.fetch(:log_stdout, true),
        trace:       ls.fetch(:trace, true),
        async:       ls.fetch(:async, true),
        include_pid: ls.fetch(:include_pid, false),
        color:       true
      )
    end

    def setup_apm
      apm_settings = Legion::Settings.dig(:api, :elastic_apm) || {}
      return unless apm_settings[:enabled]

      require 'elastic-apm'

      config = build_apm_config(apm_settings)
      ElasticAPM.start(**config)
      @apm_running = true
      log.info "Elastic APM started: server=#{config[:server_url]} service=#{config[:service_name]}"
    rescue LoadError => e
      handle_exception(e, level: :debug, operation: 'service.setup_apm', availability: 'missing')
      log.info 'elastic-apm gem is not installed, starting without APM'
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_apm')
    end

    def shutdown_apm
      return unless @apm_running

      ElasticAPM.stop if defined?(ElasticAPM) && ElasticAPM.running?
      @apm_running = false
      log.info 'Elastic APM stopped'
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.shutdown_apm')
    end

    def setup_api(**)
      if @api_thread&.alive?
        log.warn 'API already running, skipping duplicate setup_api call'
        return
      end

      require 'legion/api'
      api_settings = Legion::Settings[:api]
      port = api_settings[:port]
      bind = api_settings[:bind]

      Legion::API.set :port, port
      Legion::API.set :bind, bind
      Legion::API.set :server, :puma
      Legion::API.set :environment, :production

      puma_cfg = api_settings[:puma]
      min_threads = puma_cfg[:min_threads]
      max_threads = puma_cfg[:max_threads]
      thread_spec = "#{min_threads}:#{max_threads}"
      puma_timeouts = {
        persistent_timeout:   puma_cfg[:persistent_timeout],
        first_data_timeout:   puma_cfg[:first_data_timeout],
        force_shutdown_after: puma_cfg[:force_shutdown_after]
      }.compact

      tls_cfg = build_api_tls_config(api_settings)
      if tls_cfg
        Legion::API.set :ssl_bind_options, tls_cfg
        Legion::API.set :server_settings, { quiet: true, Threads: thread_spec, **puma_timeouts,
                                            **ssl_server_settings(tls_cfg, bind, port) }
        log.info "Starting Legion API (TLS) on #{bind}:#{port}"
      else
        require 'puma'
        puma_log = ::Puma::LogWriter.new(StringIO.new, StringIO.new)
        Legion::API.set :server_settings, { log_writer: puma_log, quiet: true, Threads: thread_spec, **puma_timeouts }
        log.info "Starting Legion API on #{bind}:#{port}"
      end

      Legion::Service.mount_api_identity(api_settings: api_settings)

      # Mount RBAC middleware after Identity — reads env['legion.rbac_principal']
      # set by Identity::Middleware above. Only mount when a compatible RBAC
      # integration is present and enabled to avoid mixed-version request
      # failures.
      if defined?(Legion::Rbac::Middleware) &&
         defined?(Legion::Rbac::Principal) &&
         Legion::Rbac.respond_to?(:enabled?) &&
         Legion::Rbac.enabled?
        Legion::API.use Legion::Rbac::Middleware
      end

      register_extension_routes_with_api_router

      # Each listener owns its exit signal. A late exit from an old listener
      # must not request a process shutdown after a replacement has started.
      stop_requested = @api_stop_requested = Concurrent::AtomicBoolean.new(false)
      @api_thread = Thread.new do
        max_retries = api_settings[:bind_retries]
        retry_wait = api_settings[:bind_retry_wait]
        (max_retries + 1).times do |attempt|
          raise Errno::EADDRINUSE, "port #{port} already bound" if port_in_use?(bind, port)

          Legion::API.run!(traps: false)
          break
        rescue Errno::EADDRINUSE => e
          if attempt < max_retries
            handle_exception(e, level: :warn, operation: :api_bind, attempt: attempt + 1, retry_wait: retry_wait)
            sleep retry_wait
          else
            handle_exception(e, level: :error, operation: :api_bind, attempt: attempt + 1)
            Legion::Readiness.mark_not_ready(:api)
          end
        end
      ensure
        Legion::Process.quit_flag&.make_true unless stop_requested.true?
      end
      Legion::Readiness.mark_ready(:api)
    rescue LoadError => e
      handle_exception(e, level: :warn, operation: 'service.setup_api', dependency: 'api')
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue StandardError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'API startup failed') do |failure|
        handle_exception(failure, level: :warn, operation: 'service.setup_api', error_class: failure.error_class)
      end
    end

    # Authentication owns the claims. Identity resolves them before RBAC
    # and library routes can inspect the principal. Ordinary local calls
    # without configured authentication retain their system audit principal.
    def self.mount_api_identity(api_settings:, **)
      require 'legion/identity/middleware'

      auth = api_settings[:auth]
      unless auth.is_a?(Hash) && [true, false].include?(auth[:enabled])
        raise Legion::Settings::ValidationError, [{ module: :api, path: 'auth.enabled', message: 'must be a boolean' }]
      end

      enabled = auth[:enabled]
      Legion::API.use Legion::API::Middleware::Auth, enabled: true, api_keys: auth[:api_keys] if enabled

      required = enabled || Legion::Identity::Middleware.require_auth?(bind: api_settings[:bind], mode: Legion::Mode.current)
      Legion::API.use Legion::Identity::Middleware, require_auth: required, bind: api_settings[:bind]
    end

    def register_extension_routes_with_api_router
      return unless defined?(Legion::API) && Legion::API.respond_to?(:router)
      return unless defined?(Legion::Extensions)

      count = 0
      Legion::Extensions.loaded_extension_modules.each do |ext_mod|
        next unless ext_mod.respond_to?(:routes) && ext_mod.routes.is_a?(Hash)

        ext_mod.routes.each_value do |route_entry|
          Legion::API.router.register_extension_route(
            lex_name:       route_entry[:lex_name],
            amqp_prefix:    ext_mod.respond_to?(:amqp_prefix) ? ext_mod.amqp_prefix : "lex.#{route_entry[:lex_name].to_s.tr('_', '.')}",
            component_type: route_entry[:component_type],
            component_name: route_entry[:runner_name],
            method_name:    route_entry[:function].to_s,
            runner_class:   route_entry[:runner_class],
            runner_module:  route_entry[:runner_module],
            extension:      route_entry[:extension],
            settings_path:  route_entry[:settings_path],
            definition:     route_entry[:definition]
          )
          count += 1
        end
      end
      log.info "[Routes] backfilled #{count} extension routes with API router" if count.positive?
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.register_extension_routes_with_api_router')
    end

    def setup_llm(**)
      log.info 'Setting up Legion::LLM'
      require 'legion/llm'
      Legion::Settings.register_library(:llm, Legion::LLM::Settings.default)
      preload_llm_providers
      if @reloading
        # A forced settings load does not fire the ordinary reload callback.
        routing = Legion::LLM::Routing::SettingsState
        routing.current # Install the callback if no request has run yet.
        updated = routing.reload!(llm_settings: Legion::Settings[:llm], extension_settings: Legion::Settings[:extensions])
        raise ArgumentError, 'Invalid routing settings on reload' unless updated
      end
      Legion::LLM.start
      Legion::Readiness.mark_ready(:llm)
      log.info 'Legion::LLM started'
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue LoadError, StandardError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'LLM startup failed') do |failure|
        handle_exception(failure, level: :warn, operation: :setup_llm, error_class: failure.error_class)
      end
      Legion::Readiness.mark_not_ready(:llm)
    end

    def preload_llm_providers
      require 'legion/extensions/llm'
      gems = llm_provider_gems
      gems.each do |gem_name, require_path|
        require require_path
        log.debug "[service] loaded #{gem_name}"
      rescue LoadError => e
        log.warn "[service] #{gem_name} failed to load: #{e.message}"
      rescue StandardError => e
        handle_exception(e, level: :warn, operation: "service.preload_llm_provider.#{gem_name}")
      end
      registered = defined?(Legion::LLM::Call::Registry) ? Legion::LLM::Call::Registry.all_instances : []
      log.info "[service] llm providers preloaded gems=#{gems.size} instances=#{registered.size}"
    rescue LoadError => e
      handle_exception(e, level: :warn, operation: 'service.preload_llm_providers', availability: 'lex-llm not installed')
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.preload_llm_providers')
    end

    def llm_provider_gems
      specs = if defined?(Bundler)
                Bundler.load.specs.map { |s| s.respond_to?(:name) ? s.name : s[:name].to_s }
              else
                Gem::Specification.latest_specs.map(&:name)
              end
      specs.filter_map do |name|
        next unless name.start_with?('lex-llm-') && name != 'lex-llm-ledger'

        provider_name = name.delete_prefix('lex-llm-').tr('-', '_')
        require_path = "legion/extensions/llm/#{provider_name}"
        [name, require_path]
      end
    end

    def gaia_requested?(**)
      return false unless @gaia_requested

      config = Legion::Settings[:gaia]
      config.is_a?(Hash) && config[:enabled] == true &&
        config[:learning].is_a?(Hash) && [true, false].include?(config[:learning][:enabled])
    end

    def setup_gaia(**)
      return Legion::Readiness.mark_skipped(:gaia) unless @gaia_requested

      config = Legion::Settings[:gaia]
      return Legion::Readiness.mark_skipped(:gaia) if config.is_a?(Hash) && config[:enabled] == false

      unless gaia_requested?
        log.warn 'Invalid GAIA configuration. Check gaia.enabled and gaia.learning.enabled.'
        return Legion::Readiness.mark_not_ready(:gaia)
      end

      log.info 'Setting up Legion::Gaia'
      require 'legion/gaia'
      @gaia_boot_attempted = true
      Legion::Gaia.boot(research: method(:gaia_research), current_source: method(:gaia_current_source))
      learning = Legion::Settings[:gaia][:learning][:enabled] == true && !Legion::Gaia.router_mode?
      unless Legion::Gaia.started? && (!learning || Legion::Gaia.status[:learning_ready])
        log.warn 'Legion::Gaia did not start with the requested capabilities'
        return Legion::Readiness.mark_not_ready(:gaia)
      end

      Legion::Readiness.mark_ready(:gaia)
      log.info 'Legion::Gaia booted'
    rescue LoadError => e
      handle_exception(e, level: :error, handled: false, operation: 'service.setup_gaia', availability: 'missing')
      Legion::Readiness.mark_not_ready(:gaia)
      raise
    rescue FrozenError
      raise
    rescue Legion::Gaia::InvalidAgentError, RuntimeError, IOError, SystemCallError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA startup failed') do |failure|
        handle_exception(failure, level: :warn, operation: 'service.setup_gaia', error_class: failure.error_class)
      end
      Legion::Readiness.mark_not_ready(:gaia)
    end

    # The executive supplies the tools admitted for this goal. Resolve the
    # current process owner here, after identity discovery, on each grant.
    def gaia_research(worker_id:, operation_id:, names:, authorized_owner:, **)
      return if names.empty?

      owner = gaia_research_owner
      return unless owner && authorized_owner.call(identity: owner[:user_id])

      require 'legion/mcp'
      identity = owner.slice(:user_id, :tenant_id).compact.merge(worker_id: worker_id)
      Legion::MCP::Server.for_tools(identity: identity, names: names, conversation_id: operation_id) do
        gaia_research_owner == owner && authorized_owner.call(identity: owner[:user_id])
      end
    end

    # Knowledge is optional. Version 0.6.29 can recheck document revisions
    # without another model call. Unavailable evidence cannot support a claim.
    def gaia_current_source(worker_id:, authorized_owner:, sources:, spans: nil, **)
      return false unless defined?(Legion::Extensions::Knowledge::Helpers::CorpusReceipts.current_sources?)
      return false unless worker_id && worker_id == Legion::Gaia.agent_id
      return false if spans && !block_given?

      current = gaia_research_owner do |owner, principal|
        next false unless authorized_owner.call(identity: owner[:user_id])

        query = { sources: sources, request_identity: principal }
        query[:spans] = spans if spans
        quotes = nil
        valid = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.current_sources?(**query) { |evidence| quotes = evidence }
        next false unless valid == true && (!spans || quotes)
        next false unless worker_id == Legion::Gaia.agent_id && gaia_research_owner == owner && authorized_owner.call(identity: owner[:user_id])

        yield quotes if spans
        true
      end
      current == true
    end

    def gaia_research_owner(**)
      return unless personal_gaia_listener? && Legion::Gaia.started? && !Legion::Gaia.router_mode?
      return if Legion::Settings[:client][:shutting_down]

      principal = Legion::Identity::Middleware.system_principal(bind: Legion::Settings[:api][:bind])
      user_id = principal.to_caller_hash.dig(:requested_by, :principal_id)
      return unless user_id

      owner = { user_id: user_id, tenant_id: Legion::Settings[:data][:tenant_id], db_principal_id: Legion::Identity::Process.db_principal_id }
      block_given? ? yield(owner, principal) : owner
    end
    private :gaia_research, :gaia_research_owner, :gaia_current_source

    def rediscover_gaia(**)
      return unless gaia_requested? && @gaia_boot_attempted && Legion::Gaia.started?

      Legion::Gaia.registry&.rediscover
      Legion::Gaia.refresh_bootstrap
      bind_memory_snapshot
      return unless personal_gaia_listener? && !Legion::Gaia.router_mode?

      principal = Legion::Identity::Middleware.system_principal(bind: Legion::Settings[:api][:bind])
      identity = principal.to_caller_hash.dig(:requested_by, :principal_id)
      Legion::Gaia.bootstrap_owner(identity: identity) if identity
    end

    # A shared listener has no person at boot. Its first verified human
    # request will select the owner using the normal request middleware.
    def personal_gaia_listener?(**)
      return false unless @api_enabled && gaia_requested? && Legion::Settings[:gaia][:learning][:enabled] == true
      return false unless Legion::Mode.agent? || Legion::Mode.lite?

      require 'legion/identity/middleware'
      api = Legion::Settings[:api]
      api[:enabled] == true && api[:auth].is_a?(Hash) && api[:auth][:enabled] == false &&
        Legion::Identity::Middleware::LOOPBACK_BINDS.include?(api[:bind])
    end
    private :personal_gaia_listener?

    def setup_apollo(**)
      log.info 'Setting up Legion::Apollo'
      require 'legion/apollo'
      Legion::Apollo.start
      Legion::Apollo::Local.start
      Legion::Readiness.mark_ready(:apollo)
      log.info 'Legion::Apollo started'
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue LoadError, StandardError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'Apollo startup failed') do |failure|
        handle_exception(failure, level: :warn, operation: :setup_apollo, error_class: failure.error_class)
      end
      Legion::Readiness.mark_not_ready(:apollo)
    end

    def setup_dispatch
      require 'legion/dispatch'
      Legion::Dispatch.resume!
      Legion::Dispatch.dispatcher.start
      log.info "[Service] Dispatch started (strategy: #{Legion::Dispatch.dispatcher.class.name})"
    end

    def setup_transport
      log.info 'Setting up Legion::Transport'
      require 'legion/transport'
      Legion::Settings.merge_settings('transport', Legion::Transport::Settings.default)
      Legion::Transport::Connection.setup
      log.info 'Legion::Transport connected'
    end

    def setup_identity
      require_relative 'identity/process'
      require_relative 'identity/broker'
      require_relative 'identity/lease'
      require_relative 'identity/lease_renewer'
      require_relative 'identity/request'
      require_relative 'identity/middleware'

      # Resolve identity from available providers (Phase 4 adds real providers)
      require_relative 'identity' unless defined?(Legion::Identity::Resolver)

      Legion::Identity::Resolver.resolve!

      unless Legion::Identity::Resolver.resolved?
        Legion::Identity::Process.bind_fallback!
        log.info "[Identity] fallback identity: #{Legion::Identity::Process.canonical_name}"
      end

      # Phase 5: Swap from bootstrap RMQ credentials to identity-scoped credentials.
      # Gate on vault_connected? + dynamic_rmq_creds? — NOT on resolved? (fallback identity
      # still needs scoped creds via the mode-based role).
      if Legion::Crypt.respond_to?(:vault_connected?) && Legion::Crypt.vault_connected? &&
         Legion::Crypt.respond_to?(:dynamic_rmq_creds?) && Legion::Crypt.dynamic_rmq_creds? &&
         Legion::Crypt.respond_to?(:swap_to_identity_creds) &&
         !Legion::Mode.lite?
        log.info '[Identity] swapping to identity-scoped RMQ credentials'
        Legion::Crypt.swap_to_identity_creds(mode: Legion::Mode.current)
      end

      # Re-resolve secrets for any identity-scoped lease:// refs (task 2.25)
      Legion::Settings.resolve_secrets! if Legion::Settings.respond_to?(:resolve_secrets!)

      # Fire-and-forget JWKS prefetch
      jwks_url = Legion::Settings.dig(:identity, :jwks_endpoint) || Legion::Settings.dig(:crypt, :jwt, :jwks_endpoint)
      if jwks_url && defined?(Legion::Crypt::JwksClient)
        Legion::Crypt::JwksClient.prefetch!(jwks_url)
        Legion::Crypt::JwksClient.start_background_refresh!(jwks_url)
      end

      log.info "[Identity] resolved=#{Legion::Identity::Process.resolved?} mode=#{Legion::Mode.current} queue_prefix=#{Legion::Identity::Process.queue_prefix}"
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_identity')
      Legion::Identity::Process.bind_fallback! if defined?(Legion::Identity::Process) && !Legion::Identity::Process.resolved?
    ensure
      Legion::Readiness.mark_ready(:identity)
    end

    def setup_logging_transport
      return unless defined?(Legion::Transport::Connection)
      return unless Legion::Transport::Connection.session_open?

      lt_settings = begin
        Legion::Settings.dig(:logging, :transport) || {}
      rescue StandardError => e
        handle_exception(e, level: :debug, operation: 'service.setup_logging_transport.read_settings')
        {}
      end
      return unless lt_settings[:enabled] == true

      forward_logs = lt_settings.fetch(:forward_logs, true)
      forward_exceptions = lt_settings.fetch(:forward_exceptions, true)
      return unless forward_logs || forward_exceptions

      log_session = Legion::Transport::Connection.create_dedicated_session(name: 'legion-logging')
      @log_session = log_session
      log_channel = log_session.create_channel
      log_channel.prefetch(1)
      exchange = log_channel.topic('legion.logging', durable: true)

      if forward_logs
        Legion::Logging.log_writer = lambda { |event, routing_key:, headers: {}, properties: {}|
          begin
            next unless log_channel&.open?

            exchange.publish(
              Legion::JSON.dump(event),
              routing_key: routing_key,
              headers:     headers,
              **properties
            )
          rescue StandardError
            nil
          end
        }
      end

      if forward_exceptions
        Legion::Logging.exception_writer = lambda { |event, routing_key:, headers:, properties:|
          begin
            next unless log_channel&.open?

            exchange.publish(
              Legion::JSON.dump(event),
              routing_key: routing_key,
              headers:     headers,
              **properties
            )
          rescue StandardError
            nil
          end
        }
      end

      modes = []
      modes << 'logs' if forward_logs
      modes << 'exceptions' if forward_exceptions
      log.info("Logging transport wired: #{modes.join(' + ')} (dedicated session)")
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_logging_transport')
      teardown_logging_transport
    end

    def teardown_logging_transport
      Legion::Logging.log_writer = nil
      Legion::Logging.exception_writer = nil
      @log_session&.close if @log_session.respond_to?(:close) &&
                             (!@log_session.respond_to?(:open?) || @log_session.open?)
      @log_session = nil
    rescue StandardError => e
      handle_exception(e, level: :debug, operation: 'service.teardown_logging_transport')
      nil
    end

    def setup_alerts
      alerts_settings = Legion::Settings[:alerts]
      enabled = alerts_settings.is_a?(Hash) ? alerts_settings[:enabled] : false
      return unless enabled

      require 'legion/alerts'
      Legion::Alerts.setup
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_alerts')
    end

    def setup_metrics
      require 'legion/metrics'
      Legion::Metrics.setup
      log.debug 'Legion::Metrics initialized'
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_metrics')
    end

    def setup_task_outcome_observer
      Legion::TaskOutcomeObserver.setup
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_task_outcome_observer')
    end

    def setup_telemetry
      return unless begin
        Legion::Settings.dig(:telemetry, :enabled)
      rescue StandardError => e
        handle_exception(e, level: :debug, operation: 'service.setup_telemetry.read_enabled')
        false
      end

      require 'opentelemetry/sdk'
      require 'opentelemetry-exporter-otlp'
      require_relative 'telemetry'

      endpoint = Legion::Settings.dig(:telemetry, :otlp_endpoint) || 'http://localhost:4318'
      service_name = "legion-#{Legion::Settings[:client][:name]}"

      OpenTelemetry::SDK.configure do |c|
        c.service_name = service_name
        c.service_version = Legion::VERSION
        c.add_span_processor(
          OpenTelemetry::SDK::Trace::Export::BatchSpanProcessor.new(
            OpenTelemetry::Exporter::OTLP::Exporter.new(endpoint: endpoint)
          )
        )
      end

      log.info "OpenTelemetry initialized: endpoint=#{endpoint} service=#{service_name}"
    rescue LoadError => e
      handle_exception(e, level: :debug, operation: 'service.setup_telemetry', availability: 'missing')
      log.info 'OpenTelemetry gems not installed, starting without telemetry'
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_telemetry', endpoint: endpoint, service_name: service_name)
    end

    def setup_audit_archiver
      require_relative 'audit/archiver_actor'
      return unless Legion::Audit::ArchiverActor.enabled?

      @audit_archiver_thread = Thread.new do
        loop do
          Legion::Audit::ArchiverActor.new.run_archival
        rescue StandardError => e
          handle_exception(e, level: :error, operation: 'service.audit_archiver.run')
        ensure
          sleep Legion::Audit::ArchiverActor::INTERVAL_SECONDS
        end
      end
      @audit_archiver_thread.abort_on_exception = false
      log.info 'Audit archiver actor started'
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_audit_archiver')
    end

    def shutdown_audit_archiver
      @audit_archiver_thread&.kill
      @audit_archiver_thread = nil
    end

    def setup_safety_metrics
      require_relative 'telemetry/safety_metrics'
      Legion::Telemetry::SafetyMetrics.start
    rescue LoadError => e
      handle_exception(e, level: :debug, operation: 'service.setup_safety_metrics', availability: 'missing')
    rescue StandardError => e
      handle_exception(e, level: :debug, operation: 'service.setup_safety_metrics')
    end

    def setup_supervision
      log.info 'Setting up Legion::Supervision'
      require 'legion/supervision'
      @supervision = Legion::Supervision.setup
      log.info 'Legion::Supervision started'
    end

    def shutdown_api
      return unless @api_thread

      @api_stop_requested.make_true
      Legion::API.quit! if defined?(Legion::API) && Legion::API.running?
      @api_thread.kill
      @api_thread = nil
      Legion::Readiness.mark_not_ready(:api)
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.shutdown_api')
    end

    def shutdown(**)
      with_lifecycle_lock do
        next @shutdown_result if @shutdown_complete

        @shutdown_result = shutdown_services
        @shutdown_complete = !(@shutdown_result.is_a?(Hash) && @shutdown_result[:quiescing])
        @shutdown_result
      end
    end

    def reload(**)
      with_lifecycle_lock { reload_services }
    end

    # SIGHUP, the network watchdog and the process shutdown path can race.
    # Only the caller that acquired the lock may retire shared resources.
    def with_lifecycle_lock(**)
      lock = @lifecycle_lock ||= Mutex.new
      acquired = lock.try_lock
      return { stopped: false, quiescing: true, component: :service } unless acquired

      yield
    ensure
      lock.unlock if acquired
    end

    def shutdown_services(**)
      log.info('Legion::Service.shutdown was called')
      Legion::Settings[:client][:ready] = false
      Legion::Settings[:client][:shutting_down] = true
      prepare_memory_checkpoint
      notification = @memory_checkpoint ? { checkpoint_deferred: true } : {}
      Legion::Events.emit('service.shutting_down', **notification)

      shutdown_network_watchdog
      shutdown_audit_archiver
      shutdown_api
      shutdown_apm

      return { stopped: false, quiescing: true, component: :gaia } unless drain_gaia
      return { stopped: false, quiescing: true, component: :extensions } unless drain_extensions

      Legion::TaskOutcomeObserver.shutdown
      Legion::Metrics.reset!
      if @cluster_leader
        @cluster_leader.stop
        @cluster_leader = nil
      end

      Legion::Tools::Registry.clear

      Legion::Readiness.mark_not_ready(:extensions)

      if @llm_requested && Legion::Settings[:llm][:connected]
        shutdown_component(name: 'LLM') { Legion::LLM.shutdown }
        Legion::Readiness.mark_not_ready(:llm)
      end

      # RBAC is supplied by the optional legion-rbac plugin.
      if defined?(Legion::Rbac) && Legion::Settings.dig(:rbac, :connected)
        shutdown_component(name: 'Rbac') { Legion::Rbac.shutdown }
        Legion::Readiness.mark_not_ready(:rbac)
      end

      require 'legion/data/local'
      shutdown_component(name: 'Data') { Legion::Data.shutdown } if Legion::Settings[:data][:connected] || Legion::Data::Local.connected?
      Legion::Readiness.mark_not_ready(:data)

      Legion::Leader.reset!

      shutdown_component(name: 'Cache') { Legion::Cache.shutdown }
      Legion::Readiness.mark_not_ready(:cache)

      # Identity: cooperative shutdown of Broker (stops all LeaseRenewer threads)
      shutdown_component(name: 'Identity::Broker') { Legion::Identity::Broker.shutdown }
      Legion::Readiness.mark_not_ready(:identity)

      # JWT validation also runs on API hosts without Vault startup.
      require 'legion/crypt'
      Legion::Crypt::JwksClient.stop_background_refresh!

      teardown_logging_transport
      shutdown_component(name: 'Transport') { Legion::Transport::Connection.shutdown }
      Legion::Readiness.mark_not_ready(:transport)

      shutdown_mtls_rotation
      # Phase 5: Revoke bootstrap RMQ lease on clean shutdown (defense-in-depth;
      # lease expires naturally if process crashes before identity swap).
      shutdown_component(name: 'Crypt bootstrap lease') { Legion::Crypt.revoke_bootstrap_lease } if @crypt_started
      shutdown_component(name: 'Crypt') { Legion::Crypt.shutdown }
      Legion::Readiness.mark_not_ready(:crypt)

      Legion::Events.emit('service.shutdown')
    end

    def reload_services(**)
      @reloading = true
      log.info 'Legion::Service.reload was called'
      Legion::Settings[:client][:ready] = false
      Legion::Settings[:client][:shutting_down] = true
      prepare_memory_checkpoint

      shutdown_network_watchdog
      shutdown_api
      shutdown_apm

      return { stopped: false, quiescing: true, component: :gaia } unless drain_gaia
      return { stopped: false, quiescing: true, component: :extensions } unless drain_extensions

      Legion::TaskOutcomeObserver.shutdown
      Legion::Tools::Registry.clear
      Legion::Tools::EmbeddingCache.clear_memory

      Legion::Readiness.mark_not_ready(:extensions)

      shutdown_component(name: 'Data') { Legion::Data.shutdown } if @data_requested
      Legion::Readiness.mark_not_ready(:data)

      shutdown_component(name: 'Cache') { Legion::Cache.shutdown }
      Legion::Readiness.mark_not_ready(:cache)

      teardown_logging_transport
      shutdown_component(name: 'Transport') { Legion::Transport::Connection.shutdown }
      Legion::Readiness.mark_not_ready(:transport)

      shutdown_component(name: 'Crypt') { Legion::Crypt.shutdown }
      Legion::Readiness.mark_not_ready(:crypt)

      Legion::Readiness.wait_until_not_ready(:transport, :data, :cache, :crypt)

      reload_settings

      Legion::Crypt.start
      @crypt_started = true
      Legion::Readiness.mark_ready(:crypt)
      # Phase 5: fetch bootstrap RMQ creds after Vault reconnects on reload.
      fetch_phase5_bootstrap_creds unless Legion::Mode.lite?

      # Resolve lease:// URIs with freshly loaded settings + new Vault token.
      Legion::Settings.resolve_secrets!

      setup_transport
      Legion::Readiness.mark_ready(:transport)
      teardown_logging_transport
      setup_logging_transport

      Legion::Identity::Process.refresh_credentials

      setup_cache

      # A disconnected store can recover. A transport-only role never requested one.
      @data_requested ? setup_data : Legion::Readiness.mark_skipped(:data)

      # RBAC may not have been installed on this node.
      if @data_requested && defined?(Legion::Rbac)
        setup_rbac
      else
        Legion::Readiness.mark_skipped(:rbac)
      end

      setup_identity_before_llm(extensions: true, transport: true)

      @llm_requested ? setup_llm : Legion::Readiness.mark_skipped(:llm)
      setup_apollo
      setup_gaia

      Legion::Dispatch.resume!
      setup_supervision
      load_extensions

      # Phase 5: re-run identity resolution after extensions are loaded so that
      # any identity providers registered by lex-identity-* extensions are
      # available to the resolver (mirrors the boot-time ordering).
      setup_identity
      rediscover_gaia
      setup_memory_tracing

      db_available = Legion::Settings[:data][:connected] == true
      transport_available = Legion::Transport::Connection.session_open?
      register_loaded_extensions(transport: transport_available, db_available: db_available)

      register_core_tools

      setup_task_outcome_observer
      Legion::Crypt.cs
      setup_apm if @api_enabled
      setup_api if @api_enabled
      register_extension_routes_with_api_router if @api_enabled

      require 'legion/mcp'
      Legion::MCP.reset!
      Legion::MCP.server
      setup_network_watchdog
      Legion::Settings[:client][:ready] = true
      Legion::Events.emit('service.ready')
      log.info 'Legion has been reloaded'
    ensure
      @reloading = false
    end

    def reload_settings(**)
      Legion::Readiness.mark_not_ready(:settings)
      Legion::Settings.load(force: true, config_dirs: Legion::Settings::Loader.default_directories.select { |d| Dir.exist?(d) })
      @shutdown_complete = false
      Legion::Settings[:client][:shutting_down] = false
      Legion::Identity::Resolver.sync_mesh_client!
      Legion::Readiness.mark_ready(:settings)
    end
    private :with_lifecycle_lock, :shutdown_services, :reload_services, :reload_settings

    def load_extensions
      require 'legion/runner'
      Legion::Extensions.hook_extensions
    end

    def register_loaded_extensions(transport:, db_available:, **)
      if transport || db_available
        register_credential_providers
        Legion::Extensions.flush_pending_registrations!(transport: transport)
      end
      Legion::Readiness.mark_ready(:extensions)
    rescue StandardError
      Legion::Readiness.mark_not_ready(:extensions)
      raise
    end
    private :register_loaded_extensions

    def setup_identity_before_llm(extensions:, transport:)
      require_relative 'identity' if File.exist?(File.expand_path('identity.rb', __dir__))
      Legion::Extensions.require_identity_extensions if extensions &&
                                                        defined?(Legion::Extensions) &&
                                                        Legion::Extensions.respond_to?(:require_identity_extensions)

      db_available = defined?(Legion::Data) && Legion::Data.respond_to?(:connected?) && Legion::Data.connected?
      setup_identity if transport || db_available || personal_gaia_listener?
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_identity_before_llm')
    end

    def register_core_tools
      require 'legion/tools'
      Legion::Tools.register_all
      Legion::Tools::Discovery.discover_and_register
      future = Legion::Tools::TriggerIndex.build_async!
      if future.respond_to?(:rescue)
        @trigger_index_build_future = future.rescue do |e|
          handle_exception(e, level: :warn, operation: 'service.register_core_tools.trigger_index_build')
          nil
        end
      end
      Legion::Tools::EmbeddingCache.setup

      log.info(
        "Tools registered: #{Legion::Tools::Registry.tools.size} always, " \
        "#{Legion::Tools::Registry.deferred_tools.size} deferred"
      )
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.register_core_tools')
    end

    def setup_generated_functions
      return unless defined?(Legion::Extensions::Codegen::Helpers::GeneratedRegistry)

      loaded = Legion::Extensions::Codegen::Helpers::GeneratedRegistry.load_on_boot
      log.info("Loaded #{loaded} generated functions") if loaded.to_i.positive?
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_generated_functions')
    end

    def setup_mtls_rotation
      enabled = Legion::Settings[:security]&.dig(:mtls, :enabled)
      return unless enabled

      unless defined?(Legion::Crypt::CertRotation)
        require 'legion/crypt/mtls'
        require 'legion/crypt/cert_rotation'
      end
      return unless defined?(Legion::Crypt::CertRotation)

      @cert_rotation = Legion::Crypt::CertRotation.new
      @cert_rotation.start
      log.info '[mTLS] CertRotation started'
    rescue LoadError => e
      handle_exception(e, level: :warn, operation: 'service.setup_mtls_rotation', availability: 'missing')
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_mtls_rotation')
    end

    def shutdown_mtls_rotation
      return unless @cert_rotation

      @cert_rotation.stop
      @cert_rotation = nil
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.shutdown_mtls_rotation')
    end

    def self.log_privacy_mode_status(**)
      message = if Legion::Settings.enterprise_privacy?
                  'enterprise_data_privacy enabled: cloud LLM blocked, telemetry suppressed'
                else
                  'enterprise_data_privacy disabled: all tiers available'
                end
      log.info(message)
    rescue FrozenError
      raise
    rescue RuntimeError, SystemCallError, IOError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'Privacy status unavailable') do |failure|
        handle_exception(failure, level: :warn, operation: :log_privacy_mode_status, error_class: failure.error_class)
      end
      nil
    end

    # Let GAIA finish its own bounded heartbeat drain and final write. Injecting
    # Timeout::Error can interrupt that critical section and strand its barrier.
    def drain_gaia(**)
      return true unless @gaia_boot_attempted || @gaia_drain

      if @gaia_drain && !@gaia_drain.alive?
        previous = @gaia_drain
        @gaia_drain = nil
        return true if previous.value
      end
      return true unless @gaia_drain || Legion::Gaia.started? || Legion::Gaia.shutdown_pending?

      Legion::Readiness.mark_not_ready(:gaia)
      @gaia_drain ||= Thread.new do
        Thread.current.report_on_exception = false
        Legion::Gaia.shutdown if Legion::Gaia.started? || Legion::Gaia.shutdown_retryable?
        wait_for_gaia_shutdown
      end
      # Use the same validated interval as the heartbeat worker.
      timeout = Legion::Settings[:gaia][:shutdown][:heartbeat_wait_timeout]
      return true if @gaia_drain.join(timeout + Legion::Readiness::DRAIN_TIMEOUT)&.value

      log.warn 'GAIA shutdown is incomplete. Shared services remain open. Retry shutdown or reload to finish pending work.'
      false
    rescue FrozenError
      raise
    rescue RuntimeError, IOError, SystemCallError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA shutdown failed') do |failure|
        handle_exception(failure, level: :warn, operation: 'service.drain_gaia', error_class: failure.error_class)
      end
      false
    ensure
      @gaia_drain = nil unless @gaia_drain&.alive?
    end

    def wait_for_gaia_shutdown(**)
      (Legion::Readiness::DRAIN_TIMEOUT * 20).times do
        break unless Legion::Gaia.shutdown_pending?
        return false if Legion::Gaia.shutdown_retryable?

        sleep 0.05
      end
      !Legion::Gaia.shutdown_pending? && !Legion::Gaia.started?
    end

    def setup_memory_tracing(**)
      return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer)
      return unless Legion::Extensions.extension_handle('lex-agentic-memory')&.dispatchable?

      tracer = Legion::Extensions::Agentic::Memory::Trace::Helpers::ErrorTracer
      tracer.setup
      @error_tracer = tracer if tracer.active?
    end

    # Keep the live generation inside this process. The optional Memory
    # plugin can arrive after GAIA starts and before rediscovery finishes.
    def memory_snapshot_scope(**)
      return unless @gaia_boot_attempted && gaia_requested?
      return unless Legion::Extensions.extension_handle('lex-agentic-memory')&.dispatchable?

      Legion::Gaia.memory_snapshot_scope
    end

    def bind_memory_snapshot(**)
      return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot)

      boot = memory_snapshot_scope
      Legion::Extensions::Agentic::Memory::Trace.bind_maintenance!(boot: boot)
      result = Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot.bind_boot!(boot: boot)
      log.warn 'Memory could not bind the current snapshot. Its checkpoint stays disabled.' unless result[:success]
    end

    # Only an active, cooperating Memory installation owns this checkpoint.
    # Capture the binding before GAIA releases its in-process generation.
    def prepare_memory_checkpoint(**)
      return if @memory_checkpoint
      return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot)

      Legion::Extensions::Agentic::Memory::Trace.bind_maintenance!(boot: nil)
      snapshot = Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot
      @memory_checkpoint = snapshot if snapshot.prepare_checkpoint(boot: memory_snapshot_scope) == true
    end

    def retire_extensions(deadline:, initiator:, **)
      unless @checkpoint_writers_drained
        status = Legion::Extensions.shutdown(deadline: deadline, initiator: initiator, reopen_dispatch: false)
        return status if %i[quiescing interrupted].include?(status)
        return :drained unless @memory_checkpoint || @error_tracer

        @checkpoint_writers_drained = true
      end
      return :quiescing if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) >= deadline

      if @error_tracer&.active?
        result = @error_tracer.shutdown
        return :quiescing if result.is_a?(Hash) && result[:success] == false
      end
      @error_tracer = nil
      return :drained unless @memory_checkpoint
      return :quiescing if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) >= deadline

      receipt = @memory_checkpoint.checkpoint_after_drain
      return :drained if receipt.is_a?(Hash) && receipt[:success] == true

      log.warn 'The Memory checkpoint is pending. Keeping local storage open for retry.'
      :quiescing
    end
    private :setup_memory_tracing, :memory_snapshot_scope, :bind_memory_snapshot, :prepare_memory_checkpoint, :retire_extensions

    def drain_extensions(**)
      timeout = Legion::Settings[:extensions][:shutdown_timeout]
      unless timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?
        raise ArgumentError, 'extensions.shutdown_timeout must be a positive, finite number'
      end

      deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + timeout
      # A prior call may have timed out just before the worker reported a
      # partial drain. Collect that result before retrying the retained work.
      attempts = @extension_drain ? 2 : 1
      attempts.times do
        status = wait_for_extension_drain(deadline: deadline)
        break if status == :waiting
        return true if status == :drained
      end

      log.warn 'Extension workers are still draining. Shared services remain open until shutdown or reload is retried.'
      false
    rescue FrozenError
      raise
    rescue RuntimeError, IOError, SystemCallError => e
      Legion::Exception::PrivateError.isolate(error: e, message: 'Extension shutdown failed') do |failure|
        handle_exception(failure, level: :warn, operation: 'service.drain_extensions', error_class: failure.error_class)
      end
      false
    end

    # Bound the caller's wait, never inject a timeout into cancellation,
    # dispatch retirement or a final extension write.
    def wait_for_extension_drain(deadline:, **)
      remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      return :waiting unless remaining.positive?

      initiator = Thread.current
      worker = @extension_drain ||= Thread.new do
        Thread.current.report_on_exception = false
        retire_extensions(deadline: deadline, initiator: initiator)
      end
      return :waiting unless worker.join(remaining)

      status = worker.value
      if status == :drained
        @memory_checkpoint = nil
        @checkpoint_writers_drained = false
      end
      @extension_drain = nil
      status
    ensure
      # An interrupted caller may miss a successful completion. Leave it for
      # the next caller. Only an exception from the worker has no result.
      @extension_drain = nil if worker && worker.status.nil?
    end

    def shutdown_component(component = nil, name: component, timeout: 5, **, &)
      raise ArgumentError, 'name is required' if name.nil?

      Timeout.timeout(timeout, &)
    rescue ArgumentError, IndexError, NameError, TypeError, FrozenError, RangeError, ZeroDivisionError
      raise
    rescue StandardError => e
      message = e.is_a?(Timeout::Error) ? "#{name} shutdown timed out after #{timeout}s" : "#{name} shutdown failed"
      Legion::Exception::PrivateError.isolate(error: e, message: message) do |failure|
        handle_exception(failure, level: :warn, operation: 'service.shutdown_component', component: name, timeout: timeout, error_class: failure.error_class)
      end
      :interrupted
    end

    def setup_network_watchdog
      return unless Legion::Settings.dig(:network, :watchdog, :enabled)

      @consecutive_failures = Concurrent::AtomicFixnum.new(0)
      threshold = Legion::Settings.dig(:network, :watchdog, :failure_threshold) || 5
      interval = Legion::Settings.dig(:network, :watchdog, :check_interval) || 15

      @network_watchdog = Concurrent::TimerTask.new(execution_interval: interval) do
        if network_healthy?
          prev = @consecutive_failures.value
          @consecutive_failures.value = 0
          if prev >= threshold
            log.info '[Watchdog] Network restored, triggering reload'
            Thread.new { Legion.reload } unless @reloading
          end
        else
          count = @consecutive_failures.increment
          log.warn "[Watchdog] Network check failed (#{count}/#{threshold})"
          if count == threshold
            log.error '[Watchdog] Network failure threshold reached, pausing actors'
            Legion::Extensions.pause_actors if Legion::Extensions.respond_to?(:pause_actors)
          end
        end
      rescue StandardError => e
        handle_exception(e, level: :debug, operation: 'service.network_watchdog.check')
      end
      @network_watchdog.execute
      log.info "[Watchdog] Network watchdog started (interval=#{interval}s, threshold=#{threshold})"
    rescue StandardError => e
      handle_exception(e, level: :warn, operation: 'service.setup_network_watchdog')
    end

    def shutdown_network_watchdog
      @network_watchdog&.shutdown
      @network_watchdog = nil
    end

    def network_healthy?
      return true if defined?(Legion::Transport::Connection) && Legion::Transport::Connection.lite_mode?

      checks = []
      checks << Legion::Transport::Connection.session_open? if Legion::Settings[:transport][:connected]
      if Legion::Settings[:data][:connected] && defined?(Legion::Data::Connection)
        checks << (Legion::Data::Connection.sequel&.test_connection rescue false) # rubocop:disable Style/RescueModifier
      end
      checks << Legion::Cache.connected? if Legion::Settings[:cache][:connected] && defined?(Legion::Cache)
      return true if checks.empty?

      checks.any?
    rescue StandardError => e
      handle_exception(e, level: :debug, operation: 'service.network_healthy?')
      false
    end

    private

    # Phase 5: fetch short-lived bootstrap RMQ credentials from Vault.
    # Called after Crypt.start (boot) and after Crypt.start (reload).
    # Service owns the gate so Crypt.fetch_bootstrap_rmq_creds can be unconditional.
    def fetch_phase5_bootstrap_creds
      return unless Legion::Crypt.respond_to?(:fetch_bootstrap_rmq_creds)
      return unless Legion::Crypt.respond_to?(:vault_connected?) && Legion::Crypt.vault_connected?
      return unless Legion::Crypt.respond_to?(:dynamic_rmq_creds?) && Legion::Crypt.dynamic_rmq_creds?

      Legion::Crypt.fetch_bootstrap_rmq_creds
    end

    def register_credential_providers
      return unless defined?(Legion::Identity::Broker) && defined?(Legion::Extensions)

      Legion::Extensions.loaded_extension_modules.each do |ext|
        identity_mod = find_credential_identity(ext)
        next unless identity_mod

        name = identity_mod.provider_name
        next if Legion::Identity::Broker.providers.include?(name)

        lease = identity_mod.provide_token
        next unless lease

        Legion::Identity::Broker.register_provider(name, provider: identity_mod, lease: lease)
        log.info "[Identity] registered credential provider #{name} with Broker"
      rescue StandardError => e
        handle_exception(e, level: :warn, operation: 'service.register_credential_providers')
      end
    end

    def find_credential_identity(ext)
      return nil unless ext.respond_to?(:const_defined?) && ext.const_defined?(:Identity, false)

      identity = ext.const_get(:Identity, false)
      return nil unless identity.respond_to?(:provider_type) && identity.provider_type == :credential
      return nil unless identity.respond_to?(:provide_token)

      identity
    end

    def bootstrap_log_level(cli_level)
      cli_level = nil if cli_level.respond_to?(:empty?) && cli_level.empty?
      return cli_level if cli_level

      raw_logging = (Legion::Settings[:logging] if Legion::Settings.respond_to?(:[]))

      level = raw_logging[:level] if raw_logging.is_a?(Hash)
      level || Legion::Logging::Settings.default[:level] || 'info'
    end

    def resolve_logger_settings
      raw_logging = (Legion::Settings[:logging] if Legion::Settings.respond_to?(:[]))
      raw_logging.is_a?(Hash) ? raw_logging : Legion::Logging::Settings.default
    end

    def port_in_use?(bind, port)
      TCPServer.new(bind, port).close
      false
    rescue Errno::EADDRINUSE
      true
    end

    def build_api_tls_config(api_settings)
      tls = api_settings[:tls] || {}
      tls = tls.each_with_object({}) { |(k, v), h| h[k.to_sym] = v }
      return nil unless tls[:enabled] == true

      cert = tls[:cert]
      key = tls[:key]

      unless cert && !cert.to_s.empty? && key && !key.to_s.empty?
        log.warn 'api.tls enabled but cert or key is missing — falling back to plain HTTP'
        return nil
      end

      {
        cert:        cert,
        key:         key,
        ca:          tls[:ca],
        verify_mode: verify_mode_for(tls[:verify])
      }.compact
    end

    def build_apm_config(apm)
      {
        server_url:               apm[:server_url] || 'http://localhost:8200',
        api_key:                  apm[:api_key],
        secret_token:             apm[:secret_token],
        api_buffer_size:          apm[:api_buffer_size] || 256,
        api_request_size:         apm[:api_request_size] || '750kb',
        api_request_time:         apm[:api_request_time] || '10s',
        capture_body:             apm.fetch(:capture_body, 'off'),
        capture_headers:          apm.fetch(:capture_headers, true),
        capture_env:              apm.fetch(:capture_env, true),
        disable_send:             apm.fetch(:disable_send, false),
        environment:              apm[:environment] || Legion::Settings[:environment] || 'development',
        framework_name:           'LegionIO',
        framework_version:        Legion::VERSION,
        hostname:                 apm[:hostname] || Legion::Settings[:client][:name],
        ignore_url_patterns:      apm[:ignore_url_patterns] || %w[/api/health /api/ready],
        logger:                   Legion::Logging.log,
        pool_size:                apm[:pool_size] || 1,
        service_name:             apm[:service_name] || 'LegionIO',
        service_node_name:        apm[:service_node_name] || Legion::Settings[:client][:name],
        service_version:          apm[:service_version] || Legion::VERSION,
        transaction_sample_rate:  apm[:sample_rate] || 1.0,
        verify_server_cert:       apm.fetch(:verify_server_cert, true),
        central_config:           apm.fetch(:central_config, true),
        span_frames_min_duration: apm[:span_frames_min_duration]
      }.compact
    end

    def ssl_server_settings(tls_cfg, bind, port)
      return {} unless tls_cfg

      { binds: ["ssl://#{bind}:#{port}?cert=#{tls_cfg[:cert]}&key=#{tls_cfg[:key]}"] }
    end

    def verify_mode_for(verify)
      case verify.to_s
      when 'none' then 'none'
      when 'mutual' then 'force_peer'
      else 'peer'
      end
    end
  end
end
