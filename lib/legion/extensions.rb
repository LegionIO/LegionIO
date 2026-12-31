# frozen_string_literal: true

require 'legion/logging'
require 'legion/readiness'
require 'legion/service/settings'
require 'legion/dispatch'
require 'legion/extensions/core'
require 'legion/extensions/enabled_path'
require 'legion/extensions/actors/timed'
require 'legion/extensions/catalog'
require 'legion/extensions/handle_registry'
require 'legion/extensions/permissions'
require 'legion/runner'
require 'timeout'

module Legion
  module Extensions
    SUBMODULE_SKIP = %i[VERSION Actor Actors Runners Helpers Transport Data].freeze
    @pending_registrations = Concurrent::Array.new
    @registration_draining = Concurrent::AtomicBoolean.new(false)
    @registration_flush_started = true

    class << self
      include Legion::Logging::Helper

      def setup
        hook_extensions
      end

      def hook_extensions
        @timer_tasks = []
        @loop_tasks = []
        @once_tasks = []
        @poll_tasks = []
        @subscription_tasks = []
        @local_tasks = []
        @actors = []
        @running_instances = Concurrent::Array.new
        @loaded_extensions = []
        reset_runtime_handles!
        @pending_registrations ||= Concurrent::Array.new
        @registration_flush_started = false

        find_extensions

        phases = group_by_phase
        llm_base_entries, llm_extension_entries = extract_llm_extension_entries!(phases)
        llm_phases_loaded = false
        phases.each do |phase_num, entries|
          unless llm_phases_loaded || before_llm_extension_phase?(phase_num)
            load_llm_extension_phases(llm_base_entries, llm_extension_entries)
            llm_phases_loaded = true
          end

          @pending_actors = Concurrent::Array.new
          load_phase_extensions(phase_num, entries)
          hook_phase_actors(phase_num)
        end
        load_llm_extension_phases(llm_base_entries, llm_extension_entries) unless llm_phases_loaded

        transition_loaded_extensions(:running)
        Catalog.flush_persisted_transitions

        load_yaml_agents
      end

      attr_reader :local_tasks

      def timers_pending?(**)
        @running_instances&.any? { |actor| actor.is_a?(Legion::Extensions::Actors::Timed) && !actor.timer_drained? } == true
      end

      def shutdown(deadline: nil, initiator: Thread.current, reopen_dispatch: true, **)
        shutdown_start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        deadline ||= shutdown_start + Legion::Settings[:extensions][:shutdown_timeout]

        transition_loaded_extensions(:stopping)
        @running_instances&.uniq!(&:object_id)

        @running_instances&.each do |instance|
          instance.cancel if instance.respond_to?(:cancel)
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: :cancel_extension_actor)
        end

        if @subscription_pool
          @subscription_pool.shutdown
          remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          unless @subscription_pool.wait_for_termination([remaining, 0].max)
            log.warn 'Subscription workers are still active. Keeping their dependencies open.'
            return :quiescing
          end
          @subscription_pool = nil
        end

        # Stop every producer before waiting. A shared deadline bounds the
        # entire drain, even when several long-running timers are active.
        @running_instances&.grep(Legion::Extensions::Actors::Timed)&.each do |actor|
          next if actor.wait_for_timer(deadline: deadline, initiator: initiator)

          log.warn "Timer callback still active for #{actor.class}. Keeping its dependencies open."
          return :quiescing
        end

        @running_instances&.grep(Legion::Extensions::Actors::Callbacks)&.each do |actor|
          next if actor.wait_for_callbacks(deadline: deadline, initiator: initiator)

          log.warn "Callback still active for #{actor.class}. Keeping its dependencies open."
          return :quiescing
        end
        drain_remaining_actors(deadline: deadline)

        remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        unless Legion::Dispatch.reset!(timeout: [remaining, 0].max, initiator: initiator, reopen: reopen_dispatch)
          log.warn 'Local jobs are still running. Keeping their dependencies open.'
          return :quiescing
        end

        # Retire each owner only after callbacks and local work drain.
        # If a later hook fails, retry from that owner without closing earlier ones twice.
        until @running_instances.nil? || @running_instances.empty?
          actor = @running_instances.first
          actor.shutdown if actor.is_a?(Legion::Extensions::Actors::Timed) && actor.respond_to?(:shutdown) && actor.method(:shutdown) != actor.method(:cancel)
          @running_instances.shift
        end

        transition_loaded_extensions(:stopped) { |name| unregister_capabilities(name) }
        @extensions = nil
        @packaged_extension_paths = nil
        @packaged_extension_owner_by_path = nil
        duration = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - shutdown_start
        log.info "Successfully shut down all actors (#{duration.round(1)}s)"
      end

      def drain_remaining_actors(deadline:, **)
        while (remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)).positive?
          active = @running_instances&.any? do |inst|
            next false if inst.is_a?(Legion::Extensions::Actors::Timed) || inst.is_a?(Legion::Extensions::Actors::Callbacks)

            timer = inst.instance_variable_get(:@timer)
            (inst.respond_to?(:channel) && inst.instance_variable_get(:@queue)&.channel&.open?) ||
              (timer.respond_to?(:running?) && timer.running?) || inst.instance_variable_get(:@loop) == true
          end
          return unless active

          sleep [0.25, remaining].min
        end

        @running_instances&.each do |inst|
          next if inst.is_a?(Legion::Extensions::Actors::Timed) || inst.is_a?(Legion::Extensions::Actors::Callbacks)

          queue = inst.instance_variable_get(:@queue)
          queue&.channel&.close if queue&.channel.respond_to?(:close) && queue.channel.open?
          timer = inst.instance_variable_get(:@timer)
          timer&.kill if timer.respond_to?(:kill)
          inst.instance_variable_set(:@loop, false) if inst.instance_variable_defined?(:@loop)
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: :force_close_extension_actor)
        end
      end
      private :drain_remaining_actors

      # The transport consumer and local catalogue sync use the same invocation policy.
      def registration_runners(component:, **)
        return {} if component.runners.empty?

        transport = component.transport_class
        runners = component.runners.to_h do |name, info|
          runner = info.fetch(:runner_module)
          actor = component.actors[name]
          route = registration_route(transport: transport, name: name, actor: actor, info: info)
          remote = !route.nil?
          methods = info.fetch(:class_methods).to_h do |function, metadata|
            callable = remote && runner.definition_for(function)&.[](:remote_invocable) != false
            [function, metadata.slice(:args).merge(remote_invocable: callable)]
          end
          attributes = info.slice(:extension_name, :settings_path, :runner_name, :runner_class)
          attributes[:routing_key] = route
          exchange = transport.default_exchange_name
          attributes[:exchange] = exchange if exchange && exchange != component.amqp_prefix
          [name, attributes.merge(extension_class: component.name, remote_invocable: remote, class_methods: methods)]
        end
        names = runners.filter_map { |name, info| name if info[:remote_invocable] }
        if transport.catalog_routes?(names: names)
          runners.each do |name, info|
            info[:exchange] = component.lex_name
            info[:routing_key] = "#{component.lex_name}.#{name}" if info[:remote_invocable]
          end
        end
        runners
      end

      def require_identity_extensions
        # A preview can run while Settings is replacing the previous profile.
        find_extensions(refresh: true).select { |entry| entry[:category] == :identity }.each do |entry|
          gem_name = entry[:gem_name]
          ext_settings = extension_settings_for_entry(entry)

          if ext_settings.is_a?(Hash) && ext_settings.key?(:enabled) && !ext_settings[:enabled]
            Legion::Logging.info "Skipping #{gem_name} identity preload because it's disabled"
            next
          end

          Catalog.register(gem_name)
          register_extension_handle(gem_name, state:                    :registered,
                                              latest_installed_version: latest_installed_version(gem_name))
          ensure_namespace(entry[:const_path]) if entry[:segments].length > 1
          gem_load(entry)
        end
      end

      def pause_actors
        @running_instances&.each do |inst|
          timer = inst.instance_variable_get(:@timer)
          timer&.shutdown if timer.respond_to?(:shutdown)
        rescue StandardError => e
          Legion::Logging.error "pause_actors: #{e.class}: #{e.message}"
        end
        Legion::Logging.warn 'All actors paused'
      end

      def load_phase_extensions(phase_num, entries)
        lifecycle_ids = []
        eligible = entries.filter_map do |entry|
          gem_name = entry[:gem_name]
          unless enabled_path?(settings_path: entry[:settings_path])
            Legion::Logging.info "Skipping #{gem_name} because it's disabled"
            next
          end

          Catalog.register(gem_name)
          handle = register_extension_handle(gem_name, state:                    :registered,
                                                       latest_installed_version: latest_installed_version(gem_name))
          lifecycle_ids << handle.lifecycle_id
          entry
        end

        load_extensions_parallel(eligible, lifecycle_ids: lifecycle_ids)

        Legion::Logging.info(
          "Phase #{phase_num}: #{eligible.count} extensions loaded " \
          "(subscription:#{@subscription_tasks.count}," \
          "every:#{@timer_tasks.count}," \
          "poll:#{@poll_tasks.count}," \
          "once:#{@once_tasks.count}," \
          "loop:#{@loop_tasks.count})"
        )
      end

      def hook_phase_actors(phase_num)
        return if @pending_actors.nil? || @pending_actors.empty?

        Legion::Logging.info "Phase #{phase_num}: hooking #{@pending_actors.size} deferred actors"

        groups = group_pending_actors

        %i[once poll every loop].each do |type|
          next if groups[type].empty?

          groups[type].each { |actor| hook_actor(**actor) }
        end

        previous = @local_tasks.length
        hook_subscription_actors_pooled(groups[:subscription]) unless groups[:subscription].empty?
        dispatch_local_actors(@local_tasks.drop(previous)) if @local_tasks.length > previous

        @pending_actors.clear
      end

      def load_extensions_parallel(eligible, lifecycle_ids: nil, **)
        return if eligible.empty?

        lifecycle_ids ||= eligible.map { |entry| register_extension_handle(entry[:gem_name], state: :registered).lifecycle_id }
        if defined?(Legion::Transport::Connection) && Legion::Transport::Connection.respond_to?(:open_build_session)
          Legion::Transport::Connection.open_build_session
        end

        max_threads = Legion::Settings.dig(:extensions, :parallel_pool_size) || 24
        pool_size = [eligible.count, max_threads].min
        executor = Concurrent::FixedThreadPool.new(pool_size)

        futures = eligible.each_with_index.map do |entry, index|
          Concurrent::Promises.future_on(executor, entry, lifecycle_ids.fetch(index)) do |e, identity|
            Thread.current[:legion_build_session] = true
            load_extension(e, lifecycle_id: identity) ? e : nil
          end
        end

        begin
          results = futures.map(&:value!)
        ensure
          executor.shutdown
          executor.wait_for_termination(30)
          if defined?(Legion::Transport::Connection) && Legion::Transport::Connection.respond_to?(:close_build_session)
            Legion::Transport::Connection.close_build_session
          end
        end

        results.each_with_index do |result, idx|
          if result
            next unless transition_extension_handle(result[:gem_name], :loaded, expected_lifecycle_id: lifecycle_ids.fetch(idx),
                                                                                expected_states:       %i[registered loaded])

            Catalog.transition(result[:gem_name], :loaded)
            register_in_registry(gem_name: result[:gem_name], version: result[:version])
            @loaded_extensions.push(result[:gem_name])
          else
            next unless transition_extension_handle(eligible[idx][:gem_name], :failed, expected_lifecycle_id: lifecycle_ids.fetch(idx),
                                                                                       expected_states:       %i[registered loaded failed])

            Catalog.transition(eligible[idx][:gem_name], :failed)
            Legion::Logging.warn("#{eligible[idx][:gem_name]} failed to load")
          end
        end
      end

      def load_extension(entry, lifecycle_id: nil, **) # rubocop:disable Metrics/AbcSize
        return false unless enabled_path?(settings_path: entry[:settings_path])

        lifecycle_id ||= register_extension_handle(entry[:gem_name], state: :registered).lifecycle_id
        return false unless current_load?(name: entry[:gem_name], lifecycle_id: lifecycle_id)

        ensure_namespace(entry[:const_path]) if entry[:segments].length > 1
        return unless gem_load(entry)

        extension = Kernel.const_get(entry[:const_path])
        extension.extend Legion::Extensions::Core unless extension.singleton_class.include?(Legion::Extensions::Core)

        ext_name = entry[:segments].join('_')
        ext_settings = extension_settings_for_entry(entry)
        return false unless minimum_extension_version?(entry: entry, settings: ext_settings)

        return false unless required_services_ready?(extension: extension, ext_name: ext_name)

        has_logger = extension.respond_to?(:log)
        extension.autobuild
        return false unless current_load?(name: entry[:gem_name], lifecycle_id: lifecycle_id)

        register_capabilities(entry[:gem_name], extension.runners) if extension.respond_to?(:runners)
        write_lex_cli_manifest(entry, extension)
        register_absorber_capabilities(entry[:gem_name], extension.absorbers) if extension.respond_to?(:absorbers)

        if extension.respond_to?(:meta_actors) && extension.meta_actors.is_a?(Hash)
          extension.meta_actors.each_value do |actor|
            extension.log.debug("deferring meta actor: #{actor}") if has_logger
            @pending_actors << actor
          end
        end

        extension.actors.each_value do |actor|
          extension.log.debug("deferring literal actor: #{actor}") if has_logger
          @pending_actors << actor
        end

        # Keep actual built components with their package. Discovery evaluates
        # visibility afresh, including any explicit overrides added on reload.
        components = [extension]
        autobuild_submodules(extension, has_logger) { |child| components << child }
        return false unless current_load?(name: entry[:gem_name], lifecycle_id: lifecycle_id)

        entry[:tool_components] = components.freeze
        extension.log.info "Loaded v#{extension::VERSION}"
        Legion::Events.emit('extension.loaded', name: ext_name, version: entry[:gem_name])

        queue_registrations(components: components)

        register_extension_worker(ext_name: ext_name)
        loaded = update_extension_handle(entry[:gem_name], expected_lifecycle_id: lifecycle_id, expected_states: %i[registered loaded],
                                                          spec: entry[:spec], state: :loaded, loaded_at: Time.now,
                                                          runner_entries: components.flat_map { |component| component.runners.values },
                                                          latest_installed_version: latest_installed_version(entry[:gem_name]))
        !loaded.nil?
      rescue ArgumentError, NoMethodError, TypeError, FrozenError
        raise
      rescue StandardError => e
        handle_exception(e, level: :error, operation: :load_extension, lex: entry[:gem_name])
        false
      ensure
        if lifecycle_id && !loaded
          transition_extension_handle(entry[:gem_name], :failed, expected_lifecycle_id: lifecycle_id, expected_states: %i[registered loaded])
        end
      end

      def minimum_extension_version?(entry:, settings:, **)
        return true unless settings.is_a?(Hash) && settings[:min_version].is_a?(String)

        spec = Gem::Specification.find_by_name(entry[:gem_name])
        return true if Gem::Version.new(spec.version.to_s) >= Gem::Version.new(settings[:min_version])

        log.warn "#{entry[:gem_name]} v#{spec.version} below min_version #{settings[:min_version]}, skipping"
        false
      rescue Gem::MissingSpecError => e
        handle_exception(e, level: :warn, operation: :extension_minimum_version, gem_name: entry[:gem_name])
        true
      end
      private :minimum_extension_version?

      def register_extension_worker(ext_name:, **)
        if defined?(Legion::Data::Model::DigitalWorker)
          worker_id = "lex-#{ext_name}"
          worker = Legion::Data::Model::DigitalWorker.find_or_create(worker_id: worker_id) do |w|
            w.name            = ext_name
            w.extension_name  = ext_name
            w.lifecycle_state = 'active'
            w.risk_tier       = 'low'
            w.team            = 'extensions'
            w.consent_tier    = 'supervised'
            w.entra_app_id    = worker_id
            w.owner_msid      = 'system'
          end
          worker.update(updated_at: Time.now) if worker.updated_at
        end
      rescue ::Sequel::Error, IOError, SystemCallError => e
        handle_exception(e, level: :warn, operation: :register_extension_worker, extension: ext_name)
        nil
      end
      private :register_extension_worker

      ACTOR_TYPE_MAP = {
        Once:         :once,
        Poll:         :poll,
        Every:        :every,
        Loop:         :loop,
        Subscription: :subscription
      }.freeze

      def group_by_phase(**)
        config = Legion::Settings[:extensions]
        categories = config[:categories]

        @extensions.group_by do |entry|
          category = categories[entry[:category]]
          category&.key?(:phase) ? category[:phase] : config[:default_phase]
        end.sort_by(&:first)
      end

      def load_llm_extension_phases(base_entries, extension_entries)
        run_extension_phase(:llm_base, base_entries)

        Legion::Logging.warn 'lex-llm-* extensions discovered without lex-llm; provider loading may fail' if base_entries.empty? && extension_entries.any?

        run_extension_phase(:llm_extensions, extension_entries.sort_by { |entry| entry[:gem_name] })
      end

      def before_llm_extension_phase?(phase_num)
        phase_num.is_a?(Numeric) && phase_num < 1
      end

      def run_extension_phase(phase_num, entries)
        return if entries.empty?

        @pending_actors = Concurrent::Array.new
        load_phase_extensions(phase_num, entries)
        hook_phase_actors(phase_num)
      end

      def extract_llm_extension_entries!(phases)
        base_entries = []
        extension_entries = []

        phases.each do |(_, entries)|
          entries.delete_if do |entry|
            next false unless llm_extension_entry?(entry)

            if llm_base_extension_entry?(entry)
              base_entries << entry
            else
              extension_entries << entry
            end
            true
          end
        end
        phases.reject! { |_, entries| entries.empty? }

        [base_entries, extension_entries]
      end

      def llm_extension_entry?(entry)
        llm_base_extension_entry?(entry) || entry[:gem_name].start_with?('lex-llm-')
      end

      def llm_base_extension_entry?(entry)
        entry[:gem_name] == 'lex-llm'
      end

      def group_pending_actors
        groups = { once: [], poll: [], every: [], loop: [], subscription: [] }
        seen = Set.new
        @pending_actors.each do |actor|
          next unless seen.add?(actor.values_at(:extension_name, :settings_path, :actor_name, :actor_class))

          type = resolve_actor_type(actor[:actor_class])
          groups[type] << actor
        end
        groups
      end

      def resolve_actor_type(actor_class)
        anc = actor_class.ancestors
        ACTOR_TYPE_MAP.each do |const, type|
          return type if anc.include?(Legion::Extensions::Actors.const_get(const))
        end
        Legion::Logging.warn "Unknown actor type for #{actor_class}, defaulting to loop"
        :loop
      end

      def hook_actor(extension:, extension_name:, actor_class:, size: 1, **opts)
        ext_settings = extension_settings_for_actor(extension_name, opts[:settings_path])
        size = if ext_settings.is_a?(Hash) && ext_settings.key?(:workers)
                 ext_settings[:workers]
               elsif size.is_a? Integer
                 size
               else
                 1
               end

        extension_hash = {
          extension:       extension,
          extension_name:  extension_name,
          actor_class:     actor_class,
          size:            size,
          fallback_policy: :abort,
          **opts
        }
        return unless actor_admitted?(actor: extension_hash)

        extension_hash[:running_class] = if actor_class.ancestors.include? Legion::Extensions::Actors::Subscription
                                           actor_class
                                         else
                                           actor_class.new
                                         end

        return if extension_hash[:running_class].respond_to?(:enabled?) && !extension_hash[:running_class].enabled?

        if actor_class.ancestors.include? Legion::Extensions::Actors::Every
          @timer_tasks.push(extension_hash)
          @running_instances << extension_hash[:running_class]
        elsif actor_class.ancestors.include? Legion::Extensions::Actors::Once
          @once_tasks.push(extension_hash)
          @running_instances << extension_hash[:running_class]
        elsif actor_class.ancestors.include? Legion::Extensions::Actors::Loop
          @loop_tasks.push(extension_hash)
          @running_instances << extension_hash[:running_class]
        elsif actor_class.ancestors.include? Legion::Extensions::Actors::Poll
          @poll_tasks.push(extension_hash)
          @running_instances << extension_hash[:running_class]
        elsif actor_class.ancestors.include? Legion::Extensions::Actors::Subscription
          hook_subscription_actors_pooled([extension_hash])
        else
          Legion::Logging.fatal "#{actor_class} did not match any actor classes (ancestors: #{actor_class.ancestors.first(5).map(&:to_s)})"
        end
      end

      def register_in_registry(gem_name:, version: nil, description: nil)
        return unless defined?(Legion::Registry)
        return if Legion::Registry.lookup(gem_name)

        capabilities = read_gemspec_capabilities(gem_name)
        entry = Legion::Registry::Entry.new(
          name:         gem_name,
          version:      version,
          description:  description,
          capabilities: capabilities,
          airb_status:  'pending',
          risk_tier:    'low'
        )
        Legion::Registry.register(entry)
        register_sandbox_policy(gem_name: gem_name, capabilities: capabilities)
      end

      def register_sandbox_policy(gem_name:, capabilities: [])
        return unless defined?(Legion::Sandbox)

        Legion::Sandbox.register_policy(gem_name, capabilities: capabilities)
      end

      private

      def registration_route(transport:, name:, actor:, info:, **)
        return unless actor && actor[:actor_class] <= Legion::Extensions::Actors::Subscription

        klass = actor[:actor_class]
        return unless klass.remote_invocable && actor_admitted?(actor: actor) && resolve_remote_invocable(**actor)
        return unless klass.instance_method(:queue).owner == Legion::Extensions::Actors::Subscription
        # Fixed handlers ignore the function in the envelope. Do not advertise a
        # multi-function runner through a subscription that selects only one.
        return if info[:class_methods].size > 1 && %i[runner_function function action].any? { |key| klass.method_defined?(key, false) }

        transport.runner_routing_key(name: name, actor: actor)
      end

      def queue_registrations(components:, **)
        # Keep separate groups for sibling components with the same runner names.
        groups = components.map { |component| registration_runners(component: component) }.reject(&:empty?)
        return if groups.empty?

        @pending_registrations ||= Concurrent::Array.new
        @pending_registrations.concat(groups)
        flush_pending_registrations!(immediate: true) if @registration_flush_started
      end

      def local_registration_runner(**)
        return unless extension_handle('lex-lex')&.dispatchable? && Legion::Settings[:data][:connected] == true

        entry = @extensions&.find { |item| item[:gem_name] == 'lex-lex' }
        component = entry&.dig(:tool_components, 0)
        actor = component&.actors&.[](:register)
        return unless actor && actor_admitted?(actor: actor)

        component.runners.dig(:register, :runner_module)
      end

      def flush_pending_registrations!(immediate: false, transport: true, **)
        @pending_registrations ||= Concurrent::Array.new
        @registration_flush_started = true
        loop do
          return false unless @registration_draining.make_true

          begin
            return false unless drain_pending_registrations(immediate: immediate, transport: transport)
          ensure
            @registration_draining.make_false
          end
          return true if @pending_registrations.empty?
        end
      end
      public :flush_pending_registrations!

      def drain_pending_registrations(immediate:, transport:)
        runner = local_registration_runner unless @pending_registrations.empty?
        until @pending_registrations.empty?
          if runner
            # A competing consumer cannot refresh this process's static cache.
            version = Gem.loaded_specs['lex-lex']&.version
            batch = version && version >= Gem::Version.new('0.3.7')
            groups = batch ? @pending_registrations.to_a.dup : [@pending_registrations.first]
            count = groups.size
            result = Legion::Runner.run(runner_class: runner, function: 'save', args: { opts: batch ? groups : groups.first },
                                        check_subtask: false, generate_task: false)
            accepted = result[:success] == true && result.dig(:result, :success) == true
          elsif transport
            message, count = registration_message(pending: @pending_registrations, immediate: immediate)
            result = message.publish(publisher_confirm: true, mandatory: true, return_result: true, spool: false)
            # Older transports publish without a result.
            accepted = result.nil? || result == true || (result.is_a?(Hash) && result[:accepted] == true && result[:status] == :accepted)
          else
            return false
          end
          unless accepted
            raise 'Local extension registration failed' if runner

            log.warn "[Extensions] registration failed, retaining #{@pending_registrations.size} registrations"
            return false
          end
          @pending_registrations.shift(count)
        end
        true
      end

      def registration_message(pending:, immediate:, **)
        require 'legion/transport/messages/lex_register'

        limit = Legion::Transport::Messages::LexRegister.max_payload_bytes
        raise ArgumentError, 'transport.max_payload_bytes must be a positive Integer' unless limit.is_a?(Integer) && limit.positive?

        count = pending.size
        while count.positive?
          opts = immediate && count == 1 ? pending.first : pending.first(count)
          message = Legion::Transport::Messages::LexRegister.new(function: 'save', opts: opts)
          return [message, count] if message.encode_message.bytesize <= limit

          if count > 1
            count /= 2
          else
            pending[0, 1] = split_registration(group: pending.first)
          end
        end
      end

      # Preserve the runner identity on every fragment. A function's signature
      # must travel intact, so a single oversized signature cannot be split.
      def split_registration(group:, **)
        return group.each_slice((group.size + 1) / 2).map(&:to_h) if group.size > 1

        name, runner = group.first
        methods = runner.fetch(:class_methods)
        raise Legion::Transport::PayloadTooLarge, 'A single runner function exceeds transport.max_payload_bytes' if methods.size < 2

        methods.each_slice((methods.size + 1) / 2).map { |slice| { name => runner.merge(class_methods: slice.to_h) } }
      end

      # Depth-first collection of modules responding to `runner_modules`.
      # Boundary namespaces (Runners, Actor, ...) are pruned, and constants
      # whose canonical name does not match their position (aliases like
      # LlmPlexus) are skipped so a module is collected exactly once.
      def collect_loaded_extension_modules(mod, found)
        mod.constants(false).each do |const_name|
          next if SUBMODULE_SKIP.include?(const_name)

          child = mod.const_get(const_name, false)
          next unless child.is_a?(Module)
          next unless child.name == "#{mod.name}::#{const_name}"

          found << child if child.respond_to?(:runner_modules)
          collect_loaded_extension_modules(child, found)
        end
      rescue StandardError => e
        Legion::Logging.warn("[Extensions] loaded_extension_modules scan of #{mod}: #{e.message}")
      end

      # The lex gem owning a module's namespace: the deepest packaged const
      # path that is a prefix of the module path (Agentic::Affect::Emotion ->
      # lex-agentic-affect, Llm::Plexus -> lex-llm-plexus). Returns nil when
      # no packaged gem owns the namespace.
      def owner_lex_name(mod, owners: @packaged_extension_owner_by_path)
        return nil unless owners

        parts = mod.name.to_s.split('::')
        idx = parts.index('Extensions')
        return nil unless idx

        (parts.length - 1).downto(idx + 1) do |i|
          path = "Legion::Extensions::#{parts[(idx + 1)..i].join('::')}"
          return owners[path] if owners.key?(path)
        end
        nil
      end

      def packaged_lex_names
        gem_names_for_discovery.filter_map { |spec| spec[:name] if spec[:name].start_with?('lex-') }
      end

      def packaged_owners(names:, entries: [])
        by_name = entries.to_h { |entry| [entry[:gem_name], entry] }
        names.each_with_object({}) do |name, owners|
          entry = by_name.fetch(name) { build_extension_entry(name, :default, {}, nesting: false) }
          owners[entry[:const_path]] = name
        end.freeze
      end

      def autobuild_submodules(extension, has_logger, &)
        return unless extension.is_a?(Module)

        find_extensions unless @packaged_extension_paths
        extension.constants(false).each do |const_name|
          next if SUBMODULE_SKIP.include?(const_name)

          # Check before const_get can trigger an autoload. A gemspec can also
          # leave a VERSION-only namespace long before its entry point runs.
          const_path = "#{extension.name}::#{const_name}"
          next if @packaged_extension_paths.include?(const_path)

          submod = extension.const_get(const_name, false)
          next unless submod.is_a?(Module) && submod.name == const_path

          inject_core_into_subextension!(extension, submod, const_name)
          next unless submod.respond_to?(:autobuild)

          autobuild_one_submodule(extension, submod, const_name, has_logger, &)
        rescue NoMethodError, ArgumentError, TypeError
          raise
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: :autobuild_submodules, extension: extension.name, submodule: const_name)
        end
      end

      # A bundled component can declare its namespace in Ruby or supply files
      # under its parent's extension path. Actor can also name a shared base class.
      def inject_core_into_subextension!(extension, submod, const_name)
        return if submod.respond_to?(:autobuild)
        return if submod.is_a?(Class)

        has_namespace = %i[Runners Actor Actors].any? do |component|
          next false unless submod.const_defined?(component, false)
          next false if submod.autoload?(component, false)

          submod.const_get(component, false).instance_of?(Module)
        end
        return unless has_namespace || bundled_component_directory?(extension, const_name)

        submod.extend(Legion::Extensions::Core)
        log.info "[Core] auto-injected Core into submodule #{submod} of #{extension}"
      end

      def bundled_component_directory?(extension, const_name)
        return false unless extension.is_a?(Legion::Extensions::Core) && extension.extension_path

        path = File.join(extension.extension_path, camel_to_snake(const_name))
        Dir.exist?("#{path}/runners") || Dir.exist?("#{path}/actors")
      end

      def required_services_ready?(extension:, ext_name:, **)
        if extension.data_required? && Legion::Settings[:data]&.[](:connected) != true
          log.warn "#{ext_name} requires Legion::Data but isn't enabled, skipping"
          return false
        end

        if extension.cache_required? && Legion::Settings[:cache]&.[](:connected) != true
          log.warn "#{ext_name} requires Legion::Cache but isn't enabled, skipping"
          return false
        end

        if extension.crypt_required? && Legion::Settings[:crypt]&.[](:cs).nil?
          log.warn "#{ext_name} requires Legion::Crypt but isn't ready, skipping"
          return false
        end

        if extension.vault_required? && Legion::Settings[:crypt]&.[](:vault)&.[](:connected) != true
          log.warn "#{ext_name} requires Legion::Crypt::Vault but isn't enabled, skipping"
          return false
        end

        if extension.llm_required? && Legion::Settings[:llm]&.[](:connected) != true
          log.warn "#{ext_name} requires Legion::LLM but isn't enabled, skipping"
          return false
        end

        if extension.respond_to?(:skills_required?) && extension.skills_required? &&
           !Object.const_defined?('Legion::LLM::Skills', false)
          log.warn "#{ext_name} requires Legion::LLM::Skills but isn't loaded, skipping"
          return false
        end

        true
      end

      def autobuild_one_submodule(extension, submod, const_name, has_logger, &built)
        if submod.is_a?(Legion::Extensions::Core)
          return unless enabled_path?(settings_path: submod.settings_path)
          return unless required_services_ready?(extension: submod, ext_name: submod.name)
        end

        submod.autobuild
        collect_submodule_actors(submod, has_logger)
        register_submodule_capabilities(extension, submod, const_name)
        built&.call(submod) if submod.is_a?(Legion::Extensions::Core)
        autobuild_submodules(submod, has_logger, &built)
      end

      def collect_submodule_actors(submod, has_logger)
        if submod.respond_to?(:meta_actors) && submod.meta_actors.is_a?(Hash)
          submod.meta_actors.each_value do |actor|
            submod.log.debug("deferring submodule meta actor: #{actor}") if has_logger
            @pending_actors << actor
          end
        end

        return unless submod.respond_to?(:actors)

        submod.actors.each_value do |actor|
          submod.log.debug("deferring submodule literal actor: #{actor}") if has_logger
          @pending_actors << actor
        end
      end

      def register_submodule_capabilities(extension, submod, const_name)
        return unless submod.respond_to?(:runners)

        prefix = extension.respond_to?(:lex_name) ? extension.lex_name : extension.name
        register_capabilities("#{prefix}/#{const_name}", submod.runners)
      end

      def write_lex_cli_manifest(entry, extension)
        require 'legion/cli/lex_cli_manifest'

        gem_name = entry[:gem_name]
        gem_version = extension.const_defined?(:VERSION) ? extension::VERSION : '0.0.0'

        manifest = Legion::CLI::LexCliManifest.new
        return unless manifest.stale?(gem_name, gem_version)

        alias_name = gem_name.delete_prefix('lex-')
        commands = build_manifest_commands(extension)
        manifest.write_manifest(gem_name: gem_name, gem_version: gem_version,
                                alias_name: alias_name, commands: commands)
      rescue StandardError => e
        Legion::Logging.debug "LexCliManifest write failed for #{gem_name}: #{e.message}"
      end

      def build_manifest_commands(extension)
        return {} unless extension.respond_to?(:runners)

        extension.runners.each_with_object({}) do |(runner_name, meta), cmds|
          runner_mod = meta[:runner_module]
          next unless runner_mod

          methods = (meta[:class_methods] || {}).each_with_object({}) do |(fn_name, fn_meta), meths|
            next if fn_name.to_s.start_with?('_')

            args = (fn_meta[:args] || []).map { |type, name| "#{name}:#{type}" }
            meths[fn_name.to_s] = { desc: fn_name.to_s.tr('_', ' '), args: args }
          end
          next if methods.empty?

          cmds[runner_name.to_s] = { class_name: runner_mod.to_s, methods: methods }
        end
      end

      def read_gemspec_capabilities(gem_name)
        spec = Gem::Specification.find_by_name(gem_name)
        raw  = spec.metadata['legion.capabilities']
        return [] unless raw

        raw.split(',').map(&:strip)
      rescue Gem::MissingSpecError => e
        Legion::Logging.debug "Extensions#read_gemspec_capabilities could not find spec for #{gem_name}: #{e.message}"
        []
      end

      def actor_admitted?(actor:, instance: nil, **)
        klass = actor[:actor_class]
        return false if klass.respond_to?(:enabled) && klass.enabled == false
        return false if instance.respond_to?(:enabled?) && !instance.enabled?
        return false unless enabled_path?(settings_path: actor[:settings_path])

        owner = actor[:extension]
        return false if owner.is_a?(Legion::Extensions::Core) && !required_services_ready?(extension: owner, ext_name: actor[:extension_name])

        config = extension_settings_for_actor(actor[:extension_name], actor[:settings_path])
        return false if config == false || (config.is_a?(Hash) && config.key?(:enabled) && config[:enabled] != true)
        return true unless config.is_a?(Hash) && actor[:actor_name]

        %i[actors runners].none? do |section|
          entries = config[section]
          entry = entries[actor[:actor_name].to_sym] if entries.is_a?(Hash)
          entry == false || (entry.is_a?(Hash) && entry.key?(:enabled) && entry[:enabled] != true)
        end
      end

      def subscription_admitted?(actor:, instance:, **)
        remote = !instance.respond_to?(:remote_invocable?) || instance.remote_invocable?
        return true if remote && actor_admitted?(actor: actor, instance: instance) && resolve_remote_invocable(**actor)

        instance.cancel if instance.respond_to?(:cancel)
        false
      end

      def hook_subscription_actors_pooled(sub_actors)
        sub_actors = sub_actors.select { |actor| actor_admitted?(actor: actor) }
        return if sub_actors.empty?

        config = Legion::Settings[:transport]
        max_channels = config[:subscription_pool_size]
        timeout = config[:subscription_prepare_timeout]
        raise ArgumentError, 'subscription_pool_size must be a positive integer' unless max_channels.is_a?(Integer) && max_channels.positive?
        unless timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?
          raise ArgumentError,
                'subscription_prepare_timeout must be positive'
        end

        prepared = []

        # Phase 1: Prepare all consumers (parallel, shared pool)
        pool_size = [sub_actors.size, max_channels].min
        @subscription_pool = Concurrent::FixedThreadPool.new(pool_size)

        sub_actors.each do |actor_hash|
          actor_class = actor_hash[:actor_class]
          size = resolve_subscription_worker_count(actor_hash)

          unless resolve_remote_invocable(**actor_hash)
            @local_tasks.push(actor_hash)
            next
          end

          size.times do
            entry = { extension: actor_hash[:extension_name], actor_hash: actor_hash, instance: nil }
            prepared << entry
            @subscription_pool.post do
              instance = actor_class.new
              next unless subscription_admitted?(actor: actor_hash, instance: instance)

              entry[:instance] = instance
              instance.prepare if instance.respond_to?(:prepare)
            rescue NotImplementedError, StandardError => e
              # A pool worker cannot raise directly onto the loading thread.
              entry[:error] = e
              handle_exception(e, level: :error, handled: false, operation: :prepare_subscription, extension: entry[:extension])
            end
          end

          actor_hash[:running_class] = actor_class
        end

        @subscription_pool.shutdown
        unless @subscription_pool.wait_for_termination(timeout)
          @subscription_pool.kill
          raise Timeout::Error, 'subscription preparation timed out'
        end

        activate_prepared_subscriptions(prepared: prepared)
      rescue NotImplementedError, StandardError
        # No later phase will own this batch if startup fails.
        prepared&.each do |entry|
          entry[:instance].cancel if entry[:instance].respond_to?(:cancel)
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: :cancel_prepared_subscription, extension: entry[:extension])
        end
        raise
      end

      def activate_prepared_subscriptions(prepared:, **)
        # Phase 2: Activate sequentially (one basic.consume at a time)
        prepared.each do |entry|
          raise entry[:error] if entry[:error]

          next unless entry[:instance]

          unless subscription_admitted?(actor: entry[:actor_hash], instance: entry[:instance])
            entry[:instance] = nil
            next
          end

          entry[:instance].activate if entry[:instance].respond_to?(:activate)
          @subscription_tasks << entry[:actor_hash] unless @subscription_tasks.last.equal?(entry[:actor_hash])
        rescue NameError, ArgumentError, TypeError, NotImplementedError
          raise
        rescue StandardError => e
          handle_exception(e, level: :error, operation: :activate_subscription, extension: entry[:extension]) unless entry[:error]
          entry[:instance].cancel if entry[:instance].respond_to?(:cancel)
          entry[:instance] = nil
        end
        @running_instances.concat(prepared.filter_map { |entry| entry[:instance] })
      end

      def resolve_subscription_worker_count(actor_hash)
        ext_settings = extension_settings_for_actor(actor_hash[:extension_name], actor_hash[:settings_path])

        return ext_settings[:workers] if ext_settings.is_a?(Hash) && ext_settings.key?(:workers)
        return actor_hash[:size] if actor_hash[:size].is_a?(Integer)

        actor_class = actor_hash[:actor_class]
        # Check DSL-defined consumers
        return actor_class.consumers if actor_class.respond_to?(:consumers) && actor_class.consumers.is_a?(Integer)
        # Check size method
        return actor_class.size if actor_class.respond_to?(:size) && actor_class.size.is_a?(Integer)

        1
      end

      public

      def resolve_remote_invocable(extension_name:, **opts)
        ext_settings = extension_settings_for_actor(extension_name, opts[:settings_path])
        runner_name = opts[:actor_name]&.to_sym

        # 1. Per-runner settings override
        runner_setting = ext_settings&.dig(:runners, runner_name, :remote_invocable)
        return runner_setting unless runner_setting.nil?

        # 2. Extension settings override
        ext_setting = ext_settings&.dig(:remote_invocable)
        return ext_setting unless ext_setting.nil?

        # 3. Runner class method (only if defined directly on the runner, not inherited)
        runner_class = opts[:runner_class]
        if runner_class.respond_to?(:remote_invocable?)
          owner = runner_class.method(:remote_invocable?).owner
          return runner_class.remote_invocable? if owner == runner_class.singleton_class || !owner.singleton_class?
        end

        # 4. Extension module method
        extension = opts[:extension]
        return extension.remote_invocable? if extension.respond_to?(:remote_invocable?)

        # 5. Default
        true
      end

      private

      def dispatch_local_actors(actors)
        actors.each do |actor|
          klass = actor.fetch(:actor_class)
          target = actor[:runner_class]
          if klass.public_method_defined?(:runner_class, false)
            instance = klass.new(local_registration: true)
            next unless actor_admitted?(actor: actor, instance: instance)

            target = instance.runner_class
            target = Object.const_get(target, false) if target.is_a?(String)
            if target != actor[:runner_class] && (klass.public_method_defined?(:runner_function, false) || klass.public_method_defined?(:function, false))
              actor[:runner_function] = instance.find_function
            end
            actor[:runner_class] = target
          elsif target.nil?
            path = klass.to_s.sub('::Actor::', '::Runners::')
            unless Object.const_defined?(path, false)
              log.warn "[LocalDispatch] runner not found for #{actor[:extension_name]}: #{path}"
              next
            end
            target = Object.const_get(path, false)
          end

          # Absorbers and legacy actor actions need an instance. Only runner
          # modules support the direct invocation contract used by Ingress.
          actor[:runner_module] = target if target.instance_of?(Module)
          actor[:running_class] = klass
          @running_instances&.push(klass)
          log.info "[LocalDispatch] registered: #{actor[:extension_name]}/#{actor[:actor_name]} target=#{target}"
        end
        reset_runner_cache
      end

      public

      # Every extension unit the framework has built: entry modules and
      # submodules, at any nesting depth. A module qualifies when it responds
      # to `runner_modules` (it was autobuilt as an extension/submodule) and an
      # owning lex gem can be resolved for its namespace. Framework modules
      # (Core, Builder, ...) have no owning gem and are never listed. The
      # handle filter applies against the OWNER gem, so Agentic::Affect::Emotion
      # is filtered against the lex-agentic-affect handle, not a synthesized
      # lex-agentic-affect-emotion.
      def loaded_extension_modules
        handles = extension_handles
        active_owners = handles.select(&:dispatchable?).to_set { |handle| handle.lex_name.to_s }
        return [] if handles.any? && active_owners.empty?

        # MCP can inspect loaded modules while a reload is replacing settings.
        # A reader needs package ownership only. It must never cache the
        # extension list for the next boot using transient role defaults.
        owners = @packaged_extension_owner_by_path || packaged_owners(names: packaged_lex_names)
        found = []
        collect_loaded_extension_modules(Legion::Extensions, found)
        found.filter_map do |mod|
          owner = owner_lex_name(mod, owners: owners)
          next nil unless owner
          next nil if handles.any? && !active_owners.include?(owner)

          mod
        end
      end

      # A private package may deliberately offer one bundled component or
      # runner. This supplements tool discovery only, never actor or API scans.
      def bundled_tool_modules(**)
        Array(@extensions).each_with_object({}) do |entry, modules|
          components = entry[:tool_components]
          next unless components && !components.first.mcp_tools? && extension_handle(entry[:gem_name])&.dispatchable?

          components.each do |component|
            opted_in = component.method(:mcp_tools?).owner != Legion::Extensions::Core && component.mcp_tools?
            next unless opted_in || component.runner_modules.any? { |runner| runner.respond_to?(:mcp_tools?) && runner.mcp_tools? }

            modules[component] = entry[:gem_name]
          end
        end
      end

      # Legacy capability registration - now handled by Tools::Discovery
      def unregister_capabilities(gem_name)
        return unless defined?(Legion::Tools::Registry) && Legion::Tools::Registry.respond_to?(:unregister_extension)

        Legion::Tools::Registry.unregister_extension(gem_name)
      end

      def register_absorber_capabilities(_gem_name, _absorbers); end

      def register_capabilities(_gem_name, _runners); end

      def gem_load(entry)
        gem_name     = entry[:gem_name]
        require_path = entry[:require_path]
        spec         = Gem::Specification.find_by_name(gem_name)
        gem_dir      = spec.gem_dir
        entry[:spec] = spec
        entry[:version] = spec.version.to_s
        require "#{gem_dir}/lib/#{require_path}"
        true
      rescue Gem::MissingSpecError => e
        Legion::Logging.warn "#{gem_name} gem not found: #{e.message}"
        nil
      rescue LoadError => e
        Legion::Logging.warn "#{gem_name} failed to load: #{e.message}"
        nil
      end

      def ensure_namespace(const_path)
        parts   = const_path.split('::')
        current = ::Legion::Extensions
        parts[2...-1].each do |part|
          current.const_set(part, Module.new) unless current.const_defined?(part, false)
          current = current.const_get(part, false)
        end
      end

      def gem_names_for_discovery
        if defined?(Bundler)
          Bundler.load.specs.map { |s| { name: s.name, version: s.version.to_s } }
        else
          Gem::Specification.latest_specs.map { |s| { name: s.name, version: s.version.to_s } }
        end
      end

      def apply_role_filter(entries: @extensions, role: Legion::Settings[:role], **)
        return if role.nil? || role[:profile].nil?

        profile = role[:profile].to_sym
        allowed = allowed_gem_names_for_profile(profile, role, entries: entries)
        return if allowed.nil?

        before = entries.count
        entries.select! { |entry| allowed.include?(entry[:gem_name]) }
        log.info "Role profile :#{profile} filtered #{before} -> #{entries.count} extensions"
      end

      def core_extension_names
        %w[codegen conditioner exec health lex log metering node ping scheduler tasker task_pruner telemetry
           transformer].freeze
      end

      def ai_extension_names
        native_llm_extension_names
      end

      def native_llm_extension_names
        %w[
          llm
          llm-anthropic
          llm-azure-foundry
          llm-bedrock
          llm-gemini
          llm-ledger
          llm-mlx
          llm-ollama
          llm-openai
          llm-vertex
          llm-vllm
        ].freeze
      end

      def legacy_ai_extension_names
        %w[azure-ai bedrock claude foundry gemini ollama openai xai].freeze
      end

      def service_extension_names
        %w[consul github http microsoft_teams nomad redis s3 tfe vault].freeze
      end

      def other_extension_names
        %w[chef elastic_app_search elasticsearch influxdb memcached pagerduty pushbullet pushover slack sleepiq smtp
           sonos ssh todoist twilio].freeze
      end

      def dev_agentic_names
        %w[attention coldstart curiosity dream empathy flow habit memory metacognition mood narrator personality
           reflection salience temporal tick volition].freeze
      end

      def agentic_extension_names(entries: @extensions, **)
        known_gem_names = (
          core_extension_names + service_extension_names + other_extension_names +
            ai_extension_names + legacy_ai_extension_names
        ).map { |n| "lex-#{n}" }
        Array(entries).reject { |entry| known_gem_names.include?(entry[:gem_name]) }.map { |entry| entry[:gem_name] }
      end

      def categorize_and_order(gem_names)
        ext_settings = Legion::Settings[:extensions]
        agentic = ext_settings[:agentic] || {}
        gem_names = gem_names.uniq.reject do |name|
          name.start_with?('lex-agentic-') && (agentic_blocked?(name, agentic) || !agentic_allowed?(name, agentic))
        end
        categories   = ext_settings[:categories]
        lists        = {
          identity: Array(ext_settings[:identity]),
          core:     Array(ext_settings[:core]),
          ai:       Array(ext_settings[:ai]),
          gaia:     Array(ext_settings[:gaia])
        }
        ctx = {
          blocked:    Array(ext_settings[:blocked]),
          categories: categories,
          gem_set:    gem_names.to_set,
          ordered:    [],
          claimed:    Set.new
        }

        collect_list_category_gems(lists, ctx)
        collect_prefix_category_gems(gem_names, ctx)

        (gem_names.to_a - ctx[:claimed].to_a - ctx[:blocked]).sort.each do |gn|
          ctx[:ordered] << build_extension_entry(gn, :default, categories, nesting: false)
        end

        ctx[:ordered]
      end

      def check_reserved_words(gem_name, known_org: true)
        return if known_org

        bare          = gem_name.delete_prefix('lex-')
        first_segment = bare.split('-').first

        configured_prefixes = begin
          Array(::Legion::Settings.dig(:extensions, :reserved_prefixes))
        rescue StandardError => e
          Legion::Logging.debug "Extensions#check_reserved_words failed to read reserved_prefixes: #{e.message}"
          []
        end
        reserved_prefixes = configured_prefixes.empty? ? %w[core ai agentic gaia identity] : configured_prefixes

        configured_words = begin
          Array(::Legion::Settings.dig(:extensions, :reserved_words))
        rescue StandardError => e
          Legion::Logging.debug "Extensions#check_reserved_words failed to read reserved_words: #{e.message}"
          []
        end
        reserved_words = configured_words.empty? ? %w[transport cache crypt data settings json logging llm rbac legion] : configured_words

        if reserved_prefixes.include?(first_segment)
          ::Legion::Logging.warn(
            "#{gem_name} uses reserved prefix '#{first_segment}' — " \
            "it will be loaded in the #{first_segment} category namespace"
          )
        elsif reserved_words.include?(first_segment)
          ::Legion::Logging.warn(
            "#{gem_name} uses reserved word '#{first_segment}' as its first segment — " \
            'this may shadow framework modules'
          )
        end
      end

      def find_extensions(refresh: false, preview_role: nil, **)
        # The loader has defaults before it reads the installation's role and exclusions.
        loader = Legion::Settings.get
        return [] if Legion::Readiness.status[:settings] == false
        return @extensions if @extensions && !refresh && !preview_role

        lex_names = packaged_lex_names
        entries = categorize_and_order(lex_names)

        # Filtering changes which gems may run, never which namespaces they own.
        owner_by_path = packaged_owners(names: lex_names, entries: entries)
        paths = owner_by_path.keys.to_set.freeze
        apply_role_filter(entries: entries, role: preview_role || Legion::Settings[:role])
        return [] unless loader.equal?(Legion::Settings.get)
        return entries if preview_role

        # Finish filtering before publication. Only boot can replace a completed selection.
        @packaged_extension_paths = paths if refresh || !@extensions
        @packaged_extension_owner_by_path = owner_by_path if refresh || !@extensions
        @extensions = entries if refresh || !@extensions
        @extensions
      end

      def loaded_extensions
        extension_handle_registry.loaded.map(&:lex_name)
      end

      def extension_handles
        extension_handle_registry.all
      end

      def extension_handle(name)
        extension_handle_registry.fetch(name)
      end

      def register_extension_handle(name, **attrs)
        extension_handle_registry.register(name, **attrs)
      end

      def transition_extension_handle(name, state, **)
        extension_handle_registry.transition(name, state, **)
      end

      def update_extension_handle(name, **attrs)
        extension_handle_registry.update(name, **attrs)
      end

      def reset_runtime_handles!
        extension_handle_registry.reset!
      end

      def dispatch_allowed?(lex_name)
        extension_handle_registry.dispatch_allowed?(normalize_lex_name(lex_name))
      end

      def dispatch_allowed_for_runner?(runner_class)
        lex_name = lex_name_for_runner_class(runner_class)
        return true unless lex_name

        handle = extension_handle(lex_name)
        return handle.dispatchable? if handle
        return true unless @running_instances && @packaged_extension_paths

        # A bundled runner follows its nearest packaged owner. A separate
        # gem filtered by role cannot borrow a broader parent's live handle.
        path = runner_class.to_s.split('::')
        boundary = path.index('Extensions')
        segments = extension_parts_from_const(path, boundary)
        segments.length.downto(1) do |size|
          owner = path.first(boundary + 1 + size).join('::')
          next unless @packaged_extension_paths.include?(owner)

          entry = @extensions&.find { |item| item[:const_path] == owner }
          return false unless entry && extension_handle(entry[:gem_name])&.dispatchable?

          return enabled_path?(settings_path: Array(entry[:settings_path]) + segments.drop(size))
        end
        true
      end

      def record_extension_resource(lex_name, resource_type, value)
        handle = extension_handle(lex_name) || register_extension_handle(normalize_lex_name(lex_name))
        values = Array(handle.public_send(resource_type))
        return handle if values.include?(value)

        update_extension_handle(handle.lex_name, resource_type => values + [value])
      end

      def reload_extension(name)
        gem_name = normalize_lex_name(name)
        lifecycle_id = register_extension_handle(gem_name, state: :registered, reload_state: :updating).lifecycle_id
        unregister_capabilities(gem_name)
        reset_runner_cache

        entry = @extensions&.find { |candidate| candidate[:gem_name] == gem_name }
        raise "#{gem_name} failed to reload" if entry && !load_extension(entry, lifecycle_id: lifecycle_id)

        refresh_llm_provider_registry(gem_name)
        current = update_extension_handle(gem_name, expected_lifecycle_id: lifecycle_id, expected_states: %i[registered loaded],
                                                    state: :running, reload_state: :idle, last_error: nil,
                                                    latest_installed_version: latest_installed_version(gem_name))
        return false unless current

        true
      rescue StandardError => e
        update_extension_handle(gem_name, expected_lifecycle_id: lifecycle_id, expected_states: %i[registered loaded failed],
                                          reload_state: :failed, last_error: e.message)
        raise
      end

      def current_load?(name:, lifecycle_id:, **)
        handle = extension_handle(name)
        handle && lifecycle_id && handle.lifecycle_id == lifecycle_id && %i[registered loaded].include?(handle.state)
      end
      private :current_load?

      def extension_handle_registry
        @extension_handle_registry ||= HandleRegistry.new
      end

      def refresh_llm_provider_registry(gem_name)
        return unless gem_name.start_with?('lex-llm-') && gem_name != 'lex-llm-ledger'
        return unless defined?(Legion::LLM::Call::Providers)

        Legion::LLM::Call::Providers.rediscover_all_providers
      end

      def transition_loaded_extensions(state)
        @loaded_extensions&.each do |name|
          identity = extension_handle(name)&.lifecycle_id
          next unless identity && transition_extension_handle(name, state, expected_lifecycle_id: identity)

          Catalog.transition(name, state)
          yield name if block_given?
        end
      end

      def load_yaml_agents
        @load_yaml_agents ||= begin
          require 'legion/settings/agent_loader'
          dir = default_agents_directory
          definitions = Legion::Settings::AgentLoader.load_agents(dir)
          definitions.each { |d| d[:_runner_module] = generate_yaml_runner(d) }
          definitions
        rescue LoadError => e
          Legion::Logging.debug "Extensions#load_yaml_agents failed to load agent loader: #{e.message}"
          []
        end
      end

      private

      def latest_installed_version(gem_name)
        Gem::Specification.find_all_by_name(gem_name).map(&:version).max
      rescue StandardError
        nil
      end

      def extension_settings_for_entry(entry)
        extension_settings_for_path(entry[:settings_path])
      end

      def extension_settings_for_actor(extension_name, settings_path)
        extension_settings_for_path(settings_path) || Legion::Settings.dig(:extensions, extension_name.to_sym)
      end

      def extension_settings_for_path(settings_path)
        path = Array(settings_path).map(&:to_sym)
        return nil if path.empty?

        Legion::Settings.dig(:extensions, *path)
      end

      def reset_runner_cache
        return unless defined?(Legion::Ingress) && Legion::Ingress.respond_to?(:reset_runner_cache!)

        Legion::Ingress.reset_runner_cache!
      end

      def normalize_lex_name(name)
        str = name.to_s
        str.start_with?('lex-') ? str : "lex-#{str.tr('.', '-').tr('_', '-')}"
      end

      def module_lex_name(mod)
        parts = mod.name.to_s.split('::')
        idx = parts.index('Extensions')
        return nil unless idx

        extension_parts = extension_parts_from_const(parts, idx)
        return nil if extension_parts.empty?

        "lex-#{extension_parts.join('-')}"
      end

      def lex_name_for_runner_class(runner_class)
        parts = runner_class.to_s.split('::')
        idx = parts.index('Extensions')
        return nil unless idx

        extension_parts = extension_parts_from_const(parts, idx)
        return nil if extension_parts.empty?

        "lex-#{extension_parts.join('-')}"
      end

      def extension_parts_from_const(parts, idx)
        parts[(idx + 1)..].to_a.each_with_object([]) do |part, extension_parts|
          break extension_parts if %w[Actor Actors Runners Helpers Transport Data Hooks Skills].include?(part)

          extension_parts << camel_to_snake(part)
        end
      end

      def camel_to_snake(value)
        value.to_s.gsub(/(?<!^)[A-Z]/) { "_#{Regexp.last_match(0)}" }.downcase
      end

      def default_agents_directory
        custom = Legion::Settings.dig(:agents, :directory)
        return custom if custom && Dir.exist?(custom)

        default = File.expand_path('~/.legionio/agents')
        Dir.exist?(default) ? default : nil
      rescue StandardError => e
        Legion::Logging.debug "Extensions#default_agents_directory failed: #{e.message}"
        nil
      end

      def generate_yaml_runner(definition)
        mod = Module.new
        definition[:runner][:functions].each do |func|
          method_name = func[:name].to_sym
          case func[:type]
          when 'llm'
            prompt_template = func[:prompt]
            model = func[:model]
            mod.define_method(method_name) do |**kwargs|
              prompt = prompt_template.gsub(/\{\{(\w+(?:\.\w+)*)\}\}/) do
                keys = Regexp.last_match(1).split('.').map(&:to_sym)
                kwargs.dig(*keys).to_s
              end
              if defined?(Legion::LLM)
                Legion::LLM.chat(messages: [{ role: 'user', content: prompt }], model: model,
                                 caller: { source: 'extension', command: 'llm_runner' })
              else
                { success: false, reason: :llm_unavailable }
              end
            end
          when 'script'
            command = func[:command]
            mod.define_method(method_name) do |**kwargs|
              require 'open3'
              input = Legion::JSON.dump(kwargs)
              # Authored shell syntax retains shell expansion; invocation values
              # remain JSON on stdin and are never interpolated into this command.
              stdout, stderr, status = Open3.capture3('/bin/sh', '-c', command, stdin_data: input)
              { success: status.success?, stdout: stdout, stderr: stderr, exit_code: status.exitstatus }
            end
          when 'http'
            url = func[:url]
            mod.define_method(method_name) do |**kwargs|
              require 'net/http'
              uri = URI(url)
              body = Legion::JSON.dump(kwargs)
              response = Net::HTTP.post(uri, body, 'Content-Type' => 'application/json')
              { success: response.is_a?(Net::HTTPSuccess), status: response.code.to_i, body: response.body }
            end
          end
        end
        mod
      end

      public

      def lex_prefix(names)
        names.map { |n| n.start_with?('lex-') ? n : "lex-#{n}" }
      end

      def allowed_gem_names_for_profile(profile, role, entries: @extensions, **)
        case profile
        when :core      then lex_prefix(core_extension_names)
        when :cognitive then lex_prefix(core_extension_names + agentic_extension_names(entries: entries))
        when :service   then lex_prefix(core_extension_names + service_extension_names + other_extension_names)
        when :dev       then lex_prefix(core_extension_names + ai_extension_names + dev_agentic_names)
        when :custom    then lex_prefix(Array(role[:extensions]).map(&:to_s))
        end
      end

      def collect_list_category_gems(lists, ctx)
        lists.sort_by { |cat, _| ctx[:categories].dig(cat, :tier) || 99 }.each do |cat_name, gem_list|
          gem_list.each do |gn|
            next unless ctx[:gem_set].include?(gn)
            next if ctx[:blocked].include?(gn)
            next unless ctx[:claimed].add?(gn)

            ctx[:ordered] << build_extension_entry(gn, cat_name, ctx[:categories], nesting: false)
          end
        end
      end

      def collect_prefix_category_gems(gem_names, ctx)
        prefix_cats = ctx[:categories].select { |_, v| v[:type].to_s == 'prefix' }
                                      .sort_by { |_, v| v[:tier] || 99 }
                                      .to_h
        prefix_cats.each_key do |cat_name|
          prefix  = "lex-#{cat_name}-"
          matched = gem_names.select { |gn| gn.start_with?(prefix) && !ctx[:claimed].include?(gn) }.sort
          matched.each do |gn|
            next if ctx[:blocked].include?(gn)

            ctx[:ordered] << build_extension_entry(gn, cat_name, ctx[:categories], nesting: true)
            ctx[:claimed].add(gn)
          end
        end
      end

      def build_extension_entry(gem_name, category, categories, nesting:)
        segments = Helpers::Segments.derive_segments(gem_name)
        tier     = category == :default ? 5 : (categories.dig(category, :tier) || 5)

        # Multi-segment gem names: check if the gem actually uses nested directories
        # (e.g. lex-agentic-memory -> agentic/memory/) or flat underscored naming
        # (e.g. lex-swarm-github -> swarm_github.rb). Probe the gem's lib/ to decide.
        nesting = true if segments.length > 1
        nesting = probe_nesting(gem_name, segments) if nesting && segments.length > 1

        if nesting
          const_path   = Helpers::Segments.derive_const_path(gem_name)
          require_path = Helpers::Segments.derive_require_path(gem_name)
        else
          flat_name    = gem_name.delete_prefix('lex-').tr('-', '_')
          const_path   = "Legion::Extensions::#{flat_name.split('_').map(&:capitalize).join}"
          require_path = "legion/extensions/#{flat_name}"
        end

        { gem_name: gem_name, category: category, tier: tier,
          segments: segments, const_path: const_path, require_path: require_path,
          settings_path: settings_path_for_entry(segments, nesting) }
      end

      def settings_path_for_entry(segments, nesting)
        if nesting
          segments.map(&:to_sym)
        else
          [segments.join('_').to_sym]
        end
      end

      def probe_nesting(gem_name, segments)
        gem_dir = Gem::Specification.find_by_name(gem_name).gem_dir
        nested_path = "#{gem_dir}/lib/legion/extensions/#{segments.join('/')}.rb"
        return true if File.exist?(nested_path)

        flat_path = "#{gem_dir}/lib/legion/extensions/#{segments.join('_')}.rb"
        return false if File.exist?(flat_path)

        true # default to nested if neither found
      rescue Gem::MissingSpecError
        true
      end

      def agentic_blocked?(gem_name, config)
        Array(config[:blocked]).any? { |pat| File.fnmatch(pat, gem_name) }
      end

      def agentic_allowed?(gem_name, config)
        return true if config[:allowed].nil?

        Array(config[:allowed]).any? { |pat| File.fnmatch(pat, gem_name) }
      end
    end
  end
end
