# frozen_string_literal: true

module Legion
  module Extensions
    module Transport
      include Legion::Extensions::Helpers::Transport
      include Legion::Extensions::Helpers::Logger

      attr_accessor :exchanges, :queues, :consumers, :messages
      attr_reader :default_exchange_name

      def build
        log.debug "[Transport] build start: #{lex_name}"
        @queues = []
        @exchanges = []
        @messages = []
        @consumers = []
        @runner_bindings = {}
        bindings = @subscription_bindings = {}
        record = lambda do |queue, exchange, key|
          next unless exchange.is_a?(Legion::Transport::Exchange)
          next if passive_binding?(resource: queue) || passive_binding?(resource: exchange)

          routes = (bindings[[queue.class, queue.tenant_id, queue.name]] ||= [])
          route = [exchange.class, exchange.exchange_name.dup.freeze, key.dup.freeze].freeze
          routes << route unless routes.include?(route)
        end
        @default_exchange_name = nil
        generate_base_modules
        require_transport_items

        build_e_to_e
        build_e_to_q(e_to_q, &record)
        build_e_to_q(additional_e_to_q, &record)
        auto_create_dlx_exchange
        auto_create_dlx_queue
        auto_generate_messages
        bindings.each_value(&:freeze)
        bindings.freeze
        log.info "[Transport] built exchanges=#{@exchanges.count} queues=#{@queues.count} for #{lex_name}"
      rescue StandardError => e
        log.error "[Transport] build failed for #{lex_name}"
        handle_exception(e, lex: lex_name)
      end

      def generate_base_modules
        lex_class.const_set('Transport', Module.new) unless lex_class.const_defined?('Transport', false)
        %w[Queues Exchanges Messages Consumers].each do |thing|
          next if transport_class.const_defined?(thing, false)

          transport_class.const_set(thing, Module.new)
        end
      end

      def require_transport_items
        { exchanges: @exchanges, queues: @queues, consumers: @consumers, messages: @messages }.each do |item, obj|
          Dir[File.expand_path("#{transport_path}/#{item}/*.rb")].each do |file|
            require file
            file_name = file.to_s.split('/').last.split('.').first
            obj.push(file_name) unless obj.include?(file_name)
          end
        end
      end

      def auto_create_exchange(exchange, default_exchange: false)
        if Object.const_defined? exchange
          log.warn "#{exchange} is already defined"
          return
        end
        return build_default_exchange if default_exchange

        ext_amqp = amqp_prefix
        transport_class::Exchanges.const_set(exchange.split('::').pop, Class.new(Legion::Transport::Exchange) do
          define_method(:exchange_name) { "#{ext_amqp}.#{self.class.to_s.split('::').last.downcase}" }
        end)
      end

      def auto_create_queue(queue)
        if Kernel.const_defined?(queue)
          log.warn "#{queue} is already defined"
          return
        end

        transport_class::Queues.const_set(queue.split('::').last, Class.new(Legion::Transport::Queue))
      end

      def auto_create_dlx_exchange
        return unless remote_invocable_extension?

        dlx = if transport_class::Exchanges.const_defined?('Dlx', false)
                transport_class::Exchanges::Dlx
              else
                transport_class::Exchanges.const_set('Dlx', Class.new(default_exchange) do
                  def exchange_name
                    "#{super}.dlx"
                  end

                  def default_type
                    'fanout'
                  end

                  def exchange_options
                    super.except(:type)
                  end
                end)
              end

        Legion::Transport::Connection.with_binding_channel { |channel| dlx.new(channel: channel) }
      end

      def auto_create_dlx_queue
        return unless remote_invocable_extension?
        return if transport_class::Queues.const_defined?('Dlx', false)

        Legion::Transport::Connection.with_binding_channel do |channel|
          @default_exchange_name = default_exchange.new(channel: channel).exchange_name
          name = "#{default_exchange_name}.dlx"
          dlx_queue = Legion::Transport::Queue.new(name, auto_delete: false, channel: channel)
          raise IOError, 'extension dead-letter binding not confirmed' unless dlx_queue.bind(name, routing_key: '#')
        end
      end

      def auto_generate_messages
        return unless defined?(@runners) && @runners.is_a?(Hash)

        messages_mod = transport_class::Messages
        ext_amqp = amqp_prefix
        @runners.each_value { |info| auto_generate_runner_messages(info, messages_mod, ext_amqp) }
      rescue StandardError => e
        log.error("[Transport] auto-generate messages failed: #{e.message}") if respond_to?(:log)
      end

      def auto_generate_runner_messages(runner_info, messages_mod, ext_amqp)
        runner_name = runner_info[:runner_name]
        runner_module = runner_info[:runner_module]
        return if runner_module.nil?
        return unless runner_module.respond_to?(:definition_for)

        methods = runner_module.respond_to?(:instance_methods) ? runner_module.instance_methods(false) : []
        methods.each { |method_name| auto_generate_message(runner_name, method_name, runner_module, messages_mod, ext_amqp) }
      end

      def auto_generate_message(runner_name, method_name, runner_module, messages_mod, ext_amqp)
        defn = runner_module.definition_for(method_name)
        return if defn.nil? || defn[:inputs].nil? || defn[:inputs].empty?

        class_name = "#{runner_name.to_s.split('_').collect(&:capitalize).join}#{method_name.to_s.split('_').collect(&:capitalize).join}"
        return if messages_mod.const_defined?(class_name, false)

        routing_key = "#{ext_amqp}.runners.#{runner_name}.#{method_name}"
        msg_class = Class.new(Legion::Transport::Message) do
          define_method(:exchange_name) { ext_amqp }
          define_method(:routing_key) { routing_key }
        end
        messages_mod.const_set(class_name, msg_class)
      end

      def build_e_to_q(array, &)
        array.each do |binding|
          binding[:routing_key] = nil unless binding.key? :routing_key
          binding[:to] = nil unless binding.key?(:to)
          binding[:from] = default_exchange if !binding.key?(:from) || binding[:from].nil?
          Legion::Transport::Connection.with_binding_channel(building: true) do |channel|
            bind_e_to_q(**binding, channel: channel, &)
          end
        rescue StandardError => e
          log.warn '[transport] failed to build exchange-to-queue binding ' \
                   "from=#{binding[:from].inspect} to=#{binding[:to].inspect} " \
                   "routing_key=#{binding[:routing_key].inspect} binding=#{binding.inspect}"
          handle_exception(e, handled: false, level: :warn)
          raise e
        end
      end

      def bind_e_to_q(to:, from: default_exchange, routing_key: nil, channel: nil, **, &)
        log.debug "[transport] building auto binding exchange: #{from}, routing_key: #{routing_key}, to: #{to}"
        if from.is_a? String
          from = "#{transport_class}::Exchanges::#{from.tr('.', '_').split('_').collect(&:capitalize).join}" unless from.include?('::')
          auto_create_exchange(from) unless Object.const_defined? from
        end

        if to.is_a? String
          to = "#{transport_class}::Queues::#{to.tr('.', '_').split('_').collect(&:capitalize).join}" unless to.include?('::')
          auto_create_queue(to) unless Object.const_defined?(to)
        end

        routing_key = to.to_s.split('::').last.downcase if routing_key.nil?
        bind(from, to, routing_key: routing_key, channel: channel, &)
      rescue StandardError => e
        handle_exception(e, handled: false, level: :warn, from: from, to: to, routing_key: routing_key)
        raise e
      end

      def build_e_to_e
        e_to_e.each do |binding|
          if binding[:from].is_a? String
            binding[:from] = "#{transport_class}::Exchanges::#{binding[:from].capitalize}" unless binding[:from].include?('::')
            auto_create_exchange(binding[:from]) unless Object.const_defined? binding[:from]
          end

          if binding[:to].is_a? String
            binding[:to] = "#{transport_class}::Exchanges::#{binding[:to].capitalize}" unless binding[:to].include?('::')
            auto_create_exchange(binding[:to]) unless Object.const_defined? binding[:to]
          end

          bind(binding[:from], binding[:to], binding)
        rescue StandardError => e
          handle_exception(e, handled: false, level: :warn)
          raise e
        end
      end

      def bind(from, to, routing_key: nil, channel: nil, **_options)
        options = channel ? { channel: channel } : {}
        from = (from.is_a?(String) ? Kernel.const_get(from) : from).new(**options)
        to = (to.is_a?(String) ? Kernel.const_get(to) : to).new(**options)
        result = to.bind(from, routing_key: routing_key)
        raise IOError, 'declared queue binding not confirmed' if block_given? && !result

        if result && to.is_a?(Legion::Transport::Queue)
          yield(to, from, routing_key) if block_given?
          routes = (@runner_bindings[to.class] ||= [])
          if routing_key.to_s.start_with?("#{amqp_prefix}.runners.", "#{lex_name}.") && routing_key.to_s.end_with?('.#', '.*')
            routes << [from.exchange_name, routing_key]
          end
        end
        result
      rescue StandardError => e
        raise if block_given?

        handle_exception(e, level: :fatal, from: from, to: to, routing_key: routing_key)
      end

      # The temporary build session closes before subscription activation. Keep
      # only confirmed bindings from a complete build for the receiving session.
      def subscription_bindings(queue:, expected: nil, **)
        snapshot = @subscription_bindings
        return if !snapshot || passive_binding?(resource: queue)
        raise IOError, 'subscription topology build incomplete' unless snapshot.frozen?

        current = snapshot[[queue.class, queue.tenant_id, queue.name]]
        raise IOError, 'subscription topology changed during preparation' if expected && !current.equal?(expected)

        current
      end

      def bind_subscription(queue:, bindings:, **)
        return unless subscription_bindings(queue: queue, expected: bindings)

        queue.with_binding_queue do |target|
          # Another declaration can hold the channel across a reload.
          yield if block_given?
          next unless subscription_bindings(queue: queue, expected: bindings)
          next if passive_binding?(resource: target)

          bindings.each do |source, name, key|
            # Keep topology declarations out of the caller's publisher cache.
            exchange = source.instance_cache.bind({}) { source.new(name, channel: target.channel, tenant_id: target.tenant_id) }
            next if passive_binding?(resource: exchange)

            raise IOError, 'subscription binding not confirmed' unless target.bind(exchange, routing_key: key)
          end
        end
      end

      def passive_binding?(resource:)
        queue = resource.is_a?(Legion::Transport::Queue)
        policies = [resource.default_options, queue ? resource.queue_options : resource.exchange_options]
        policies << resource.options if queue && !transport_lite_mode?
        policies.any? { |values| values.values_at(:passive, :no_declare, :exclusive).any? }
      end
      private :passive_binding?

      # A declared queue can serve a separate protocol. Use its actual bindings,
      # without re-evaluating extension hooks or retaining tenant-scoped names.
      def runner_routing_key(name:, actor:, **)
        return unless default_exchange_name

        prefix = "#{amqp_prefix}.runners.#{name}"
        bindings = @runner_bindings[runner_queue(name: name)]
        if bindings
          prefix if bindings.include?([default_exchange_name, "#{prefix}.#"])
        elsif actor[:type] == 'meta' && !@queues.include?(name.to_s)
          # Subscription#create_queue supplies the binding during activation.
          prefix
        end
      end

      # Without an explicit routing key, Dynamic publishes extension.runner.function.
      # All runners share one catalogue exchange, so a partial alternative is unsafe.
      def catalog_routes?(names:, **)
        return false if names.empty? || default_exchange_name != amqp_prefix

        names.all? do |name|
          matches = @runner_bindings.filter_map do |queue, routes|
            queue if routes.include?([lex_name, "#{lex_name}.#{name}.#"]) || routes.include?([lex_name, "#{lex_name}.#{name}.*"])
          end
          matches == [runner_queue(name: name)]
        end
      end

      def runner_queue(name:, **)
        queues = transport_class::Queues
        constant = name.to_s.split('_').map(&:capitalize).join
        queues.const_get(constant, false) if queues.const_defined?(constant, false)
      end
      private :runner_queue

      def e_to_q
        return [] if @exchanges.count != 1

        @queues.map do |queue|
          { from: @exchanges.first, to: queue, routing_key: "#{amqp_prefix}.runners.#{queue}.#" }
        end
      end

      def e_to_e
        []
      end

      def additional_e_to_q
        []
      end

      def remote_invocable_extension?
        return lex_class.remote_invocable? if lex_class.respond_to?(:remote_invocable?)

        true
      end
    end
  end
end
