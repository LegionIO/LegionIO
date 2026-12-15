# frozen_string_literal: true

require_relative 'base'
require_relative 'dsl'
require_relative 'retry_policy'
require_relative 'subscription_retries'
require_relative 'subscription_recovery'
require 'date'
require 'digest'
require 'securerandom'

module Legion
  module Extensions
    module Actors
      class UnrecoverableMessageError < StandardError; end

      class Subscription
        extend Legion::Extensions::Actors::Dsl
        include Concurrent::Async
        include Legion::Extensions::Actors::Base
        include Legion::Extensions::Actors::SubscriptionRetries
        include Legion::Extensions::Actors::SubscriptionRecovery
        include Legion::Extensions::Helpers::Transport

        define_dsl_accessor :consumers, default: 1
        define_dsl_accessor :manual_ack, default: true
        define_dsl_accessor :delay_start, default: 0
        define_dsl_accessor :block, default: false
        define_dsl_accessor :prefetch, default: 2
        define_dsl_accessor :routing_key_hint, default: nil

        QUEUE_CREATION_MUTEX = Mutex.new

        def self.pattern(routing_key = nil)
          return routing_key_hint unless routing_key

          routing_key_hint(routing_key)
        end

        def initialize(**_options)
          super()
          initialize_subscription_queue
        rescue StandardError => e
          handle_exception(e, level: :fatal)
        end

        def create_queue
          subscription_startup_checkpoint
          queue_class = QUEUE_CREATION_MUTEX.synchronize do
            if queues.const_defined?(actor_const, false)
              queues.const_get(actor_const, false)
            else
              klass = Class.new(Legion::Transport::Queue)
              klass.instance_variable_set(:@legion_binding_mutex, Mutex.new)
              klass.instance_variable_set(:@legion_binding_pending, true)
              queues.const_set(actor_const, klass)
            end
          end
          return unless queue_class.instance_variable_get(:@legion_binding_pending)

          binding_mutex = queue_class.instance_variable_get(:@legion_binding_mutex)
          binding_owned = binding_mutex.try_lock
          unless binding_owned
            @subscription_recovery_needed = true
            @subscription_setup_deferred = true
            throw :subscription_startup_deferred, :binding
          end
          return unless queue_class.instance_variable_get(:@legion_binding_pending)

          subscription_startup_checkpoint

          exchange_object = default_exchange.new
          subscription_startup_checkpoint
          queue_object = queue_class.new
          subscription_startup_checkpoint

          queue_object.bind(exchange_object, routing_key: "#{amqp_prefix}.runners.#{runner_name}.#")
          queue_class.instance_variable_set(:@legion_binding_pending, false)
        ensure
          binding_mutex.unlock if binding_owned
        end

        def queue
          if queues.const_defined?(actor_const, false)
            queue_class = queues.const_get(actor_const, false)
            return queue_class unless queue_class.instance_variable_get(:@legion_binding_pending)
          end

          create_queue
          queues.const_get(actor_const, false)
        end

        def queue_string
          @queue_string ||= "#{queues}::#{actor_const}"
        end

        def cancel(**)
          tasks = nil
          @actor_lifecycle_mutex.synchronize do
            @actor_stopping = true
            tasks = (@subscription_retries || {}).keys
            return true if @cancel_thread&.alive?
            return true if @cancel_thread && @cancel_error.nil? && @consumer_cancelled

            @cancel_error = nil
            @consumer_cancelled = false
            @cancel_thread = Thread.new { cancel_consumer_and_stop_pools }
          end
          tasks.each(&:cancel)
          true
        end

        def await_stopped(deadline: nil, **)
          return false unless @cancel_thread
          return false unless await_actor_thread(thread: @cancel_thread, deadline: deadline)

          raise @cancel_error if @cancel_error
          return false unless @consumer_cancelled
          return false unless await_subscription_retries(deadline: deadline)

          pools = [@delivery_pool, @dedicated_channel&.work_pool].compact.uniq
          pools.each do |pool|
            Array(pool.threads).each do |thread|
              return false unless await_actor_thread(thread: thread, deadline: deadline)
            end
          end
          super
        end

        def close(**)
          deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          raise ThreadError, 'subscription deliveries have not stopped' unless await_stopped(deadline: deadline)

          @actor_lifecycle_mutex.synchronize do
            @dedicated_channel.close if @dedicated_channel&.open?
            @retry_publish_channel.close if @retry_publish_channel&.open?
          end
          true
        end

        def prepare
          initialize_actor_lifecycle
          return self if Legion::Transport::Connection.lite_mode?

          with_subscription_startup(stage: :prepare) do
            next if @subscription_prepared

            subscription_startup_checkpoint
            if !@dedicated_channel || !@dedicated_channel.open?
              previous_channel = @dedicated_channel
              @dedicated_channel = create_dedicated_channel
              previous_channel.close if previous_channel && previous_channel != @dedicated_channel && previous_channel.open?
            end
            @delivery_pool = @dedicated_channel.work_pool
            subscription_startup_checkpoint
            @queue ||= queue.new
            reassign_queue_channel(@queue, @dedicated_channel)
            subscription_startup_checkpoint
            @dedicated_channel.prefetch(prefetch) if defined? prefetch
            consumer_tag = "#{Legion::Settings[:client][:name]}_#{lex_name}_#{runner_name}_#{SecureRandom.uuid}"
            @consumer = Bunny::Consumer.new(@queue.channel, @queue, consumer_tag, false, false)
            @consumer.on_delivery do |delivery_info, metadata, payload|
              with_actor_execution(delivery: true) do
                fn = nil
                message = process_message(payload, metadata, delivery_info)
                fn = find_function(message)
                log.debug "[Subscription] message received: #{lex_name}/#{fn}" if defined?(log)

                affinity_result = check_region_affinity(message)
                if affinity_result == :reject
                  log.warn '[Subscription] nack: region affinity mismatch'
                  @queue.reject(delivery_info.delivery_tag) if manual_ack
                  next
                end

                record_cross_region_metric(message) if affinity_result == :remote

                if use_runner?
                  dispatch_runner(message, runner_class, fn, check_subtask?, generate_task?)
                else
                  runner_class.send(fn, **message)
                end
                @queue.acknowledge(delivery_info.delivery_tag) if manual_ack
              rescue UnrecoverableMessageError => e
                handle_exception(e, lex: lex_name, fn: fn, routing_key: delivery_info.routing_key)
                log.warn "[Subscription] dead-lettering unrecoverable message for #{lex_name}/#{fn}: #{e.message}"
                @queue.reject(delivery_info.delivery_tag, requeue: false) if manual_ack
              rescue Legion::Transport::CONNECTOR::ChannelAlreadyClosed => e
                handle_exception(e, level: :error, operation: :subscription_settlement)
              rescue StandardError => e
                handle_exception(e, lex: lex_name, fn: fn, routing_key: delivery_info.routing_key)
                reject_or_retry(delivery_info, metadata, payload) if manual_ack
              end
            end
            @subscription_prepared = true
            log.info "[Subscription] prepared: #{lex_name}/#{runner_name}"
          end
        rescue StandardError => e
          handle_exception(e, level: :fatal)
        end

        def activate
          return subscribe if Legion::Transport::Connection.lite_mode?

          with_subscription_startup(stage: :activate) do
            next if @subscription_activated

            if !@consumer && @subscription_setup_deferred
              prepare
              throw :subscription_startup_deferred, :blocked if @subscription_setup_deferred
            end

            unless @consumer
              log.warn "[Subscription] skipping activate for #{lex_name}/#{runner_name}: no consumer (prepare failed?)"
              next
            end

            subscription_startup_checkpoint
            if @subscription_activation_uncertain
              raise IOError, 'previous subscription activation could not be cancelled' unless cancel_consumer

              @subscription_activation_uncertain = false
              subscription_startup_checkpoint
            end
            if @queue.channel.open?
              @queue.subscribe_with(@consumer)
            else
              log.warn "[Subscription] channel closed before activate for #{lex_name}/#{runner_name}, re-preparing"
              @subscription_prepared = false
              @consumer = nil
              prepare
              if @subscription_setup_deferred
                throw :subscription_startup_deferred, :blocked
              elsif @consumer && @queue.channel.open?
                @queue.subscribe_with(@consumer)
              else
                log.error "[Subscription] re-prepare failed for #{lex_name}/#{runner_name}, skipping activate"
                next
              end
            end

            @subscription_activated = true
            log.info "[Subscription] activated: #{lex_name}/#{runner_name} (consumer registered)"
          end
        end

        def include_metadata_in_message?
          true
        end

        def process_message(message, metadata, delivery_info)
          payload = if metadata.content_encoding && metadata.content_encoding == 'encrypted/cs'
                      headers = metadata.headers || {}
                      iv = headers['iv'] || headers[:iv]
                      raise UnrecoverableMessageError, "encrypted/cs message missing iv header (#{lex_name}/#{runner_name})" if iv.nil?

                      Legion::Crypt.decrypt(message, iv)
                    elsif metadata.content_encoding && metadata.content_encoding == 'encrypted/pk'
                      Legion::Crypt.decrypt_from_keypair(message: message)
                    else
                      message
                    end

          message = if metadata.content_type == 'application/json'
                      Legion::JSON.load(payload)
                    else
                      { value: payload }
                    end
          if include_metadata_in_message?
            message = message.merge(metadata.headers.transform_keys(&:to_sym)) unless metadata.headers.nil?
            message[:routing_key] = delivery_info[:routing_key]
          end

          message[:message_id] ||= metadata.message_id if metadata.respond_to?(:message_id) && metadata.message_id
          message[:correlation_id] ||= metadata.correlation_id if metadata.respond_to?(:correlation_id) && metadata.correlation_id

          message[:timestamp] = (message[:timestamp_in_ms] / 1000).round if message.key?(:timestamp_in_ms) && !message.key?(:timestamp)
          message[:datetime] = Time.at(message[:timestamp].to_i).to_datetime.to_s if message.key?(:timestamp)
          message
        end

        def find_function(message = {})
          return runner_function if actor_class.method_defined?(:runner_function, false)
          return function if actor_class.method_defined?(:function, false)
          return action if actor_class.method_defined?(:action, false)
          return message[:function] if message.key? :function

          function
        end

        def subscribe
          initialize_actor_lifecycle
          @delivery_pool = @queue.channel.work_pool unless Legion::Transport::Connection.lite_mode?
          log.info "[Subscription] subscribing: #{lex_name}/#{runner_name}"
          sleep(delay_start) if delay_start.positive?
          consumer_tag = "#{Legion::Settings[:client][:name]}_#{lex_name}_#{runner_name}_#{SecureRandom.uuid}"
          @consumer = @queue.subscribe(manual_ack: manual_ack, block: false, consumer_tag: consumer_tag) do |delivery_info, metadata, payload|
            with_actor_execution(delivery: true) do
              fn = nil

              message = process_message(payload, metadata, delivery_info)
              fn = find_function(message)
              log.debug "[Subscription] message received: #{lex_name}/#{fn}" if defined?(log)

              affinity_result = check_region_affinity(message)
              if affinity_result == :reject
                log.warn "[Subscription] nack: region affinity mismatch region=#{message[:region]} affinity=#{message[:region_affinity]}"
                @queue.reject(delivery_info.delivery_tag) if manual_ack
                next
              end

              if affinity_result == :remote
                log.debug 'Processing remote-region message ' \
                          "(region=#{message[:region]}, affinity=#{message[:region_affinity]})"
                record_cross_region_metric(message)
              end

              if use_runner?
                dispatch_runner(message, runner_class, fn, check_subtask?, generate_task?)
              else
                runner_class.send(fn, **message)
              end
              @queue.acknowledge(delivery_info.delivery_tag) if manual_ack
            rescue UnrecoverableMessageError => e
              handle_exception(e, lex: lex_name, fn: fn)
              log.warn "[Subscription] dead-lettering unrecoverable message for #{lex_name}/#{fn}: #{e.message}"
              @queue.reject(delivery_info.delivery_tag, requeue: false) if manual_ack && delivery_info
            rescue Legion::Transport::CONNECTOR::ChannelAlreadyClosed => e
              handle_exception(e, level: :error, operation: :subscription_settlement)
            rescue StandardError => e
              handle_exception(e)
              log.warn "[Subscription] retry-or-dlq for #{lex_name}/#{fn}"
              reject_or_retry(delivery_info, metadata, payload) if manual_ack && delivery_info
            end
          end
          log.info "[Subscription] subscribed: #{lex_name}/#{runner_name} (consumer registered)" if defined?(log)
        end

        private

        def cancel_consumer_and_stop_pools
          # Local cancellation requeues unacked tags. A running retry must finish
          # publishing and settling before that ownership can be transferred.
          await_subscription_retries(deadline: nil)
          subscription_startup_mutex.synchronize { @consumer_cancelled = cancel_consumer }
        rescue StandardError => e
          handle_exception(e, level: :error, operation: :subscription_cancel)
          @cancel_error = e
        ensure
          stop_consumer_pools
        end

        def cancel_consumer
          consumer = @consumer
          return true unless consumer

          channel = consumer.respond_to?(:channel) ? consumer.channel : nil
          if channel.respond_to?(:open?) && !channel.open?
            raise IOError, 'closed subscription consumer could not be deregistered from recovery' unless deregister_consumer_from_recovery(channel, consumer)
          else
            consumer.cancel
          end
          consumer_cancellation_complete?(channel: channel, consumer: consumer)
        rescue StandardError => e
          if closed_transport_error?(e) && deregister_consumer_from_recovery(channel, consumer)
            handle_exception(e, level: :debug, operation: :subscription_cancel_already_closed)
            return consumer_cancellation_complete?(channel: channel, consumer: consumer)
          end

          raise
        end

        def stop_consumer_pools
          pools = [@delivery_pool, @dedicated_channel&.work_pool].compact.uniq
          pools.each do |pool|
            next if pool.respond_to?(:running?) && !pool.running?

            pool.shutdown
          end
        rescue StandardError => e
          handle_exception(e, level: :error, operation: :subscription_pool_shutdown)
          @cancel_error ||= e
        end

        def deregister_consumer_from_recovery(channel, consumer)
          return false unless channel.respond_to?(:delete_recorded_consumer)
          return false unless channel.respond_to?(:unregister_consumer)
          return false unless consumer.respond_to?(:consumer_tag)

          channel.delete_recorded_consumer(consumer.consumer_tag)
          channel.unregister_consumer(consumer.consumer_tag)
          true
        rescue StandardError => e
          handle_exception(e, level: :error, operation: :subscription_recovery_deregister)
          false
        end

        def consumer_cancellation_complete?(channel:, consumer:)
          return true unless channel

          connection = channel.connection
          return false if connection.recovering_from_network_failure?

          # Recovery can finish a captured replay after the first deregistration.
          # Remove its record only after recovery finishes, then check for a new replay.
          channel.delete_recorded_consumer(consumer.consumer_tag)
          !connection.recovering_from_network_failure? && !channel.consumers.key?(consumer.consumer_tag)
        end

        def closed_transport_error?(error)
          connector = Legion::Transport::CONNECTOR
          names = %i[ChannelAlreadyClosed ConnectionAlreadyClosed ConnectionClosedError]
          names.any? do |name|
            connector.const_defined?(name, false) && error.is_a?(connector.const_get(name, false))
          end
        end

        def record_cross_region_metric(message)
          return unless defined?(Legion::Extensions::Telemetry::Runners::Telemetry)

          Legion::Extensions::Telemetry::Runners::Telemetry.record_cross_region(
            from_region: message[:region],
            to_region:   Legion::Region.current,
            affinity:    message[:region_affinity]
          )
        rescue StandardError => e
          log.debug "Subscription#record_cross_region_metric failed: #{e.message}" if defined?(log)
          nil
        end

        def check_region_affinity(message)
          return :local unless defined?(Legion::Region)

          region = message[:region]
          affinity = message[:region_affinity]
          Legion::Region.affinity_for(region, affinity)
        end

        def dispatch_runner(message, runner_cls, function, check_subtask, generate_task)
          unless extension_dispatch_allowed?
            log.warn "[Subscription] rejecting #{lex_name}/#{function}: extension is not accepting new work" if defined?(log)
            return { success: false, status: 'task.blocked', error: { code: 'extension_quiescing' } }
          end

          run_block = lambda {
            ctx = message.merge(runner_class: runner_cls.to_s, function: function.to_s)
            Legion::Context.with_task_context(ctx) do
              Legion::Runner.run(**message,
                                 runner_class:  runner_cls,
                                 function:      function,
                                 check_subtask: check_subtask,
                                 generate_task: generate_task)
            end
          }

          if defined?(Legion::Telemetry::OpenInference)
            Legion::Telemetry::OpenInference.chain_span(type: 'task_chain') { |_span| run_block.call }
          else
            run_block.call
          end
        end

        def extension_dispatch_allowed?
          return true unless defined?(Legion::Extensions) && Legion::Extensions.respond_to?(:dispatch_allowed?)

          Legion::Extensions.dispatch_allowed?(lex_name)
        end

        def reject_or_retry(delivery_info, metadata, payload)
          headers = metadata&.headers || {}
          retry_count = RetryPolicy.extract_retry_count(headers)
          threshold = RetryPolicy.retry_threshold

          unless RetryPolicy.should_retry?(retry_count: retry_count, threshold: threshold)
            log.warn "[Subscription] dead-lettering message after #{retry_count} retries for #{lex_name}"
            @queue.reject(delivery_info.delivery_tag, requeue: false)
            return
          end

          base_delay = Legion::Settings.dig(:fleet, :transport, :retry_base_delay_seconds) || 1
          max_delay = Legion::Settings.dig(:fleet, :transport, :retry_max_delay_seconds) || 30
          delay = [base_delay * (2**retry_count), max_delay].min
          log.info "[Subscription] retrying message in #{delay}s (attempt #{retry_count + 1}/#{threshold}) for #{lex_name}"

          retry_queue = @queue
          retry_channel = delivery_info.channel if delivery_info.respond_to?(:channel)
          retry_channel ||= retry_queue.channel
          retry_tag = delivery_info.delivery_tag

          if bunny_retry_channel?(retry_channel)
            handoff = begin
              with_retry_publisher do
                republish_to_retry_queue(
                  metadata, payload, retry_count + 1, delay: delay, queue: retry_queue
                )
              end
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :subscription_retry_handoff)
              :ambiguous
            end
            case handoff
            when :published
              settle_retry_delivery(
                queue: retry_queue, channel: retry_channel, delivery_tag: retry_tag, published: true
              )
            when :rejected
              requeue_retry_delivery(
                queue: retry_queue, channel: retry_channel, delivery_tag: retry_tag
              )
            when :unavailable
              settle_retry_delivery(
                queue: retry_queue, channel: retry_channel, delivery_tag: retry_tag, published: false
              )
            else
              # Confirmation ambiguity must never ack the original. Release its
              # prefetch slot after backoff; an accepted-but-unconfirmed copy can
              # also arrive, as required by at-least-once delivery.
              schedule_subscription_retry(delay: delay) do
                requeue_retry_delivery(queue: retry_queue, channel: retry_channel, delivery_tag: retry_tag)
              end
            end
            return
          end

          schedule_subscription_retry(delay: delay) do
            next unless retry_channel.open? && retry_queue.channel.equal?(retry_channel)

            published = republish_with_retry_count(
              metadata: metadata, payload: payload, retry_count: retry_count + 1,
              queue: retry_queue, channel: retry_channel
            )
            settle_retry_delivery(queue: retry_queue, channel: retry_channel, delivery_tag: retry_tag, published: published)
          end
        end

        def create_dedicated_channel
          s = Legion::Transport::Connection.session
          raise IOError, 'transport session unavailable' unless s&.open?

          settings = Legion::Transport::Connection.settings
          s.create_channel(nil, settings[:channel][:default_worker_pool_size], false, 10)
        end

        def reassign_queue_channel(queue_instance, new_channel)
          old_channel = queue_instance.channel
          old_channel.deregister_queue(queue_instance) if old_channel.respond_to?(:deregister_queue)
          queue_instance.instance_variable_set(:@channel, new_channel)
          new_channel.register_queue(queue_instance) if new_channel.respond_to?(:register_queue)
        end

        def bunny_retry_channel?(channel)
          defined?(Bunny::Channel) && channel.is_a?(Bunny::Channel)
        end

        def with_retry_publisher
          @retry_publisher_mutex ||= Mutex.new
          @retry_publisher_mutex.synchronize do
            @retry_publish_channel = create_retry_publisher_channel unless Legion::Transport::Publisher.channel_usable?(channel: @retry_publish_channel)
            yield @retry_publish_channel
          end
        end

        def create_retry_publisher_channel
          session = Legion::Transport::Connection.session
          raise IOError, 'transport session unavailable' unless session&.open?

          session.create_channel(nil, 1, false, 10)
        end

        def republish_to_retry_queue(metadata, payload, new_count, delay:, queue:)
          declared = false
          channel = @retry_publish_channel
          delay_ms = [(delay.to_f * 1000).ceil, 1].max
          source_id = Digest::SHA256.hexdigest(queue.name.to_s)[0, 32]
          retry_name = "legion.retry.v2.#{source_id}.#{new_count}.#{delay_ms}"
          # Redeclare on every handoff: publishing does not renew RabbitMQ's
          # unused-queue expiry, and Bunny's queue cache skips declarations.
          # The idle lease must outlive the queued message's entire delay.
          channel.queue_declare(
            retry_name,
            durable:     true,
            auto_delete: false,
            arguments:   {
              'x-queue-type':              'quorum',
              'x-message-ttl':             delay_ms,
              'x-expires':                 (delay_ms * 4) + 60_000,
              'x-dead-letter-strategy':    'at-least-once',
              'x-dead-letter-exchange':    '',
              'x-dead-letter-routing-key': queue.name,
              'x-overflow':                'reject-publish'
            }
          )
          declared = true
          headers = (metadata&.headers || {}).dup
          headers[RetryPolicy::RETRY_COUNT_HEADER] = new_count
          result = Legion::Transport::Publisher.publish(
            exchange:          channel.default_exchange,
            payload:           payload,
            envelope:          {
              routing_key:      retry_name,
              headers:          headers,
              content_type:     metadata&.content_type,
              content_encoding: metadata&.content_encoding,
              persistent:       true
            },
            publisher_confirm: true,
            mandatory:         true
          )
          status = retry_publish_result_status(result)
          log.warn "[Subscription] retry publish returned #{result[:status]}" unless status == :published
          status
        rescue Bunny::ChannelLevelException => e
          status = if declared
                     retry_handoff_ambiguous?(error: e, channel: channel) ? :ambiguous : :rejected
                   else
                     :unavailable
                   end
          handle_exception(e, level: :warn, operation: :subscription_retry_publish, status: status)
          status
        rescue StandardError => e
          status = if retry_handoff_ambiguous?(error: e, channel: channel)
                     :ambiguous
                   else
                     :rejected
                   end
          handle_exception(e, level: :warn, operation: :subscription_retry_publish, status: status)
          status
        end

        def retry_publish_result_status(result)
          status = result[:status]&.to_sym
          return :published if result[:accepted] == true && status == :accepted
          return :rejected if %i[nacked unroutable].include?(status)
          return :ambiguous if status == :confirm_timeout

          :ambiguous
        end

        def retry_handoff_ambiguous?(error:, channel:)
          return true if error.is_a?(IOError)
          return true if defined?(Timeout::Error) && error.is_a?(Timeout::Error)

          connector = Legion::Transport::CONNECTOR
          names = %i[
            ChannelAlreadyClosed ConnectionAlreadyClosed ChannelError ConnectionClosedError NetworkFailure
            TCPConnectionFailed ConnectionError ForcedConnectionCloseError ForcedChannelCloseError
          ]
          return true if names.any? do |name|
            connector.const_defined?(name, false) && error.is_a?(connector.const_get(name, false))
          end

          connection = channel.connection if channel.respond_to?(:connection)
          connection.respond_to?(:recovering_from_network_failure?) &&
            connection.recovering_from_network_failure?
        end

        def republish_with_retry_count(metadata:, payload:, retry_count:, queue:, channel:)
          headers = (metadata&.headers || {}).dup
          headers[RetryPolicy::RETRY_COUNT_HEADER] = retry_count

          result = Legion::Transport::Publisher.publish(
            exchange:  channel.default_exchange,
            payload:   payload,
            envelope:  {
              routing_key:      queue.name,
              headers:          headers,
              content_type:     metadata&.content_type,
              content_encoding: metadata&.content_encoding,
              persistent:       true
            },
            mandatory: true
          )
          result[:accepted] == true && result[:status] == :accepted
        rescue StandardError => e
          log.warn "[Subscription] republish failed, dead-lettering: #{e.message}"
          false
        end
      end
    end
  end
end
