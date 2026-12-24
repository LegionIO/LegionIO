# frozen_string_literal: true

require 'legion/extensions/actors/base'
require 'legion/extensions/actors/callbacks'
require 'legion/extensions/actors/dsl'
require 'legion/extensions/actors/retry_policy'
require 'legion/extensions/transport'
require 'legion/transport/publisher'
require 'date'
require 'securerandom'

module Legion
  module Extensions
    module Actors
      class UnrecoverableMessageError < StandardError; end

      class Subscription
        extend Legion::Extensions::Actors::Dsl
        include Concurrent::Async
        include Legion::Extensions::Actors::Base
        include Legion::Extensions::Actors::Callbacks
        include Legion::Extensions::Helpers::Transport

        class RunnerQueue < Legion::Transport::Queue; end
        private_constant :RunnerQueue

        define_dsl_accessor :consumers, default: 1
        define_dsl_accessor :manual_ack, default: true
        define_dsl_accessor :delay_start, default: 0
        define_dsl_accessor :block, default: false
        define_dsl_accessor :prefetch, default: 2
        define_dsl_accessor :routing_key_hint, default: nil

        def self.pattern(routing_key = nil)
          return routing_key_hint unless routing_key

          routing_key_hint(routing_key)
        end

        def initialize(local_registration: false, **)
          super()
          # Resolve a local actor's target without broker resources. Ordinary
          # subscribers can rely on their queue being ready before prepare.
          return if local_registration

          @queue = queue.new
          # Keep the original build when a closed channel forces re-preparation.
          @subscription_bindings = declared_queue_bindings
          # A generated queue class survives a transport restart. Its binding
          # belongs to the new session. Extensions own their declared queues.
          bind_runner_queue if @queue.is_a?(RunnerQueue)
          @queue.channel.prefetch(prefetch)
        end

        def create_queue
          queues.const_set(actor_const, Class.new(RunnerQueue))
        end

        def queue
          create_queue unless queues.const_defined?(actor_const, false)
          queues.const_get(actor_const, false)
        end

        def queue_string
          @queue_string ||= "#{queues}::#{actor_const}"
        end

        def cancel(**)
          return true unless stop_callbacks

          finish_cancellation
        end

        def wait_for_callbacks(deadline:, initiator: Thread.current, **)
          return false unless super

          finish_cancellation
        end

        def subscription_channel(**)
          # Failed preparation can leave the queue on a shared channel.
          # Only close a channel we own or have subscribed on.
          @dedicated_channel || (@queue.channel if @consumer)
        end

        def finish_cancellation(**)
          # Both transports can wait for a delivery thread in cancel. Only
          # the outside caller should do that, after the final acknowledgement.
          lock = @cancellation_lock ||= Mutex.new
          acquired = lock.try_lock
          return false unless acquired

          channel = subscription_channel
          return true unless channel&.open?

          log.debug { "Closing subscription for #{self.class}" }
          @consumer&.cancel
          channel.close
          true
        ensure
          lock.unlock if acquired
        end
        private :subscription_channel, :finish_cancellation

        def prepare(**)
          return if @callbacks_closed || (@consumer && @dedicated_channel&.open?)

          @dedicated_channel = create_dedicated_channel
          @queue = queue.new
          reassign_queue_channel(@queue, @dedicated_channel)
          @subscription_bindings &&= transport_class.subscription_bindings(queue: @queue, expected: @subscription_bindings)
          @dedicated_channel.prefetch(prefetch)
          # Lite creates the consumer when subscribe registers the callback.
          # Registration belongs to the activation phase on both transports.
          return if transport_lite_mode?

          consumer_tag = "#{Legion::Settings[:client][:name]}_#{lex_name}_#{runner_name}_#{SecureRandom.uuid}"
          @consumer = Legion::Transport::CONNECTOR::Consumer.new(@queue.channel, @queue, consumer_tag, !manual_ack, false)
          @consumer.on_delivery do |delivery_info, metadata, payload|
            with_callback { receive_delivery(delivery_info: delivery_info, metadata: metadata, payload: payload) }
          end
          log.info "[Subscription] prepared: #{lex_name}/#{runner_name}"
        rescue StandardError
          cancel
          raise
        end

        def activate(**)
          return if @callbacks_closed

          if transport_lite_mode?
            return if @consumer || !@dedicated_channel

            prepare unless @dedicated_channel.open?
            bind_declared_queue
            return subscribe
          end

          unless @consumer
            log.warn "[Subscription] skipping activate for #{lex_name}/#{runner_name}: no consumer (prepare failed?)"
            return
          end

          unless @queue.channel.open?
            log.warn "[Subscription] channel closed before activate for #{lex_name}/#{runner_name}, re-preparing"
            prepare
            unless @consumer && @queue.channel.open?
              log.error "[Subscription] re-prepare failed for #{lex_name}/#{runner_name}, skipping activate"
              return
            end
          end

          # Automatic recovery can wrap the callback while preserving the tag.
          return if @dedicated_channel&.consumers&.key?(@consumer.consumer_tag)

          bind_declared_queue
          @queue.subscribe_with(@consumer)

          log.info "[Subscription] activated: #{lex_name}/#{runner_name} (consumer registered)"
        end

        def include_metadata_in_message?
          true
        end

        def process_message(message, metadata, delivery_info)
          payload = if metadata.content_encoding && metadata.content_encoding == 'encrypted/cs'
                      headers = metadata.headers || {}
                      iv = headers['iv'] || headers[:iv]
                      if iv.nil?
                        raise Legion::Extensions::Actors::UnrecoverableMessageError,
                              "encrypted/cs message missing iv header (#{lex_name}/#{runner_name})"
                      end

                      Legion::Crypt.decrypt(message, iv)
                    elsif metadata.content_encoding && metadata.content_encoding == 'encrypted/pk'
                      Legion::Crypt.decrypt_from_keypair(metadata.headers[:public_key], message)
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

        def subscribe(**)
          log.info "[Subscription] subscribing: #{lex_name}/#{runner_name}"
          sleep(delay_start) if delay_start.positive?
          consumer_tag = "#{Legion::Settings[:client][:name]}_#{lex_name}_#{runner_name}_#{SecureRandom.uuid}"
          on_cancellation = proc { cancel }

          @consumer = @queue.subscribe(manual_ack: manual_ack, block: false, consumer_tag: consumer_tag,
                                       on_cancellation: on_cancellation) do |delivery_info, metadata, payload|
            with_callback { receive_delivery(delivery_info: delivery_info, metadata: metadata, payload: payload) }
          end
          log.info "[Subscription] subscribed: #{lex_name}/#{runner_name} (consumer registered)"
        end

        private

        def bind_runner_queue
          @queue.with_binding_queue(session: Legion::Transport::Connection.session) do |target|
            verify_subscription_owner!
            exchange = if target.equal?(@queue)
                         default_exchange.new
                       else
                         default_exchange.new(channel: target.channel, tenant_id: target.tenant_id)
                       end
            key = "#{amqp_prefix}.runners.#{runner_name}.#"
            raise IOError, 'runner queue binding not confirmed' unless target.bind(exchange, routing_key: key)
          end
        end

        def declared_queue_bindings
          return unless @queue.is_a?(Legion::Transport::Queue) && !@queue.is_a?(RunnerQueue)
          return if @dedicated_channel && @queue.channel.equal?(@dedicated_channel)
          return unless lex_class.const_defined?(:Transport, false) && transport_class.is_a?(Legion::Extensions::Transport)

          transport_class.subscription_bindings(queue: @queue)
        end

        def bind_declared_queue
          verify_subscription_owner!
          return unless @subscription_bindings

          transport_class.bind_subscription(queue: @queue, bindings: @subscription_bindings) { verify_subscription_owner! }
          # Binding can wait on the broker across a reload or shutdown.
          verify_subscription_owner!
          transport_class.subscription_bindings(queue: @queue, expected: @subscription_bindings)
        end

        def verify_subscription_owner!
          raise IOError, 'subscription owner is not accepting work' if @callbacks_closed || !extension_dispatch_allowed?
        end

        def receive_delivery(delivery_info:, metadata:, payload:, **)
          executed = settled = false
          message = process_message(payload, metadata, delivery_info)
          fn = find_function(message)
          log.debug "[Subscription] message received: #{lex_name}/#{fn}"

          affinity = check_region_affinity(message)
          if affinity == :reject
            log.warn "[Subscription] nack: region affinity mismatch region=#{message[:region]} affinity=#{message[:region_affinity]}"
            @queue.reject(delivery_info.delivery_tag) if manual_ack
            return
          end

          record_cross_region_metric(message) if affinity == :remote
          if use_runner?
            dispatch = dispatch_runner(message, runner_class, fn, check_subtask?, generate_task?) do |error:, task_id:|
              executed = error.nil?
              next if executed || !manual_ack || !delivery_info || terminal_delivery_error?(error: error)

              settled = true
              reject_or_retry(delivery_info, metadata, payload, task_id: task_id)
            end
            # A callback may enter before shutdown closes admission. Leave an
            # unstarted delivery on its channel for the existing drain to return.
            return cancel if dispatch == :draining
          else
            runner_class.send(fn, **message)
          end
          executed = true
          @queue.acknowledge(delivery_info.delivery_tag) if manual_ack
          settled = true
          cancel if Legion::Settings[:client][:shutting_down]
        rescue Legion::Extensions::Actors::UnrecoverableMessageError => e
          handle_exception(e, level: :error, operation: :reject_unrecoverable_delivery, lex: lex_name, fn: fn)
          @queue.reject(delivery_info.delivery_tag, requeue: false) if manual_ack && delivery_info && !settled
        rescue NameError, ArgumentError, TypeError
          @queue.reject(delivery_info.delivery_tag, requeue: false) if manual_ack && delivery_info && !settled
          raise
        rescue StandardError => e
          handle_exception(e, level: :error, operation: executed ? :deliver_task_outcome : :subscription_delivery, lex: lex_name, fn: fn)
          if manual_ack && delivery_info && !settled
            executed ? @queue.reject(delivery_info.delivery_tag, requeue: false) : reject_or_retry(delivery_info, metadata, payload)
          end
        end

        def terminal_delivery_error?(error:, **)
          error.is_a?(Legion::Extensions::Actors::UnrecoverableMessageError) || error.is_a?(NameError) ||
            error.is_a?(ArgumentError) || error.is_a?(TypeError)
        end

        def record_cross_region_metric(message)
          return unless defined?(Legion::Extensions::Telemetry::Runners::Telemetry)

          Legion::Extensions::Telemetry::Runners::Telemetry.record_cross_region(
            from_region: message[:region],
            to_region:   Legion::Region.current,
            affinity:    message[:region_affinity]
          )
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: :record_cross_region_metric)
          nil
        end

        def check_region_affinity(message)
          return :local unless defined?(Legion::Region)

          region = message[:region]
          affinity = message[:region_affinity]
          Legion::Region.affinity_for(region, affinity)
        end

        def dispatch_runner(message, runner_cls, function, check_subtask, generate_task, &)
          unless extension_dispatch_allowed?
            log.warn "[Subscription] rejecting #{lex_name}/#{function}: extension is not accepting new work"
            return :draining if manual_ack && Legion::Settings[:client][:shutting_down]

            return { success: false, status: 'task.blocked', error: { code: 'extension_quiescing' } }
          end

          run_block = lambda {
            ctx = message.merge(runner_class: runner_cls.to_s, function: function.to_s)
            Legion::Context.with_task_context(ctx) do
              Legion::Runner.run(**message,
                                 runner_class:  runner_cls,
                                 function:      function,
                                 check_subtask: check_subtask,
                                 generate_task: generate_task, &)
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

        def reject_or_retry(delivery_info, metadata, payload, task_id: nil)
          headers = metadata&.headers || {}
          retry_count = Legion::Extensions::Actors::RetryPolicy.extract_retry_count(headers)
          threshold = Legion::Extensions::Actors::RetryPolicy.retry_threshold

          if Legion::Extensions::Actors::RetryPolicy.should_retry?(retry_count: retry_count, threshold: threshold)
            delays = Legion::Settings[:fleet][:transport]
            base_delay = delays[:retry_base_delay_seconds]
            max_delay = delays[:retry_max_delay_seconds]
            delay = [base_delay * (2**retry_count), max_delay].min
            log.info "[Subscription] retrying message in #{delay}s (attempt #{retry_count + 1}/#{threshold}) for #{lex_name}"
            sleep(delay)
            if republish_with_retry_count(delivery_info, metadata, payload, retry_count + 1, task_id: task_id)
              @queue.acknowledge(delivery_info.delivery_tag)
              :retried
            else
              @queue.reject(delivery_info.delivery_tag, requeue: false)
            end
          else
            log.warn "[Subscription] dead-lettering message after #{retry_count} retries for #{lex_name}"
            @queue.reject(delivery_info.delivery_tag, requeue: false)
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

        def republish_with_retry_count(_delivery_info, metadata, payload, new_count, task_id: nil)
          headers = (metadata&.headers || {}).dup
          headers['task_id'] = task_id if task_id
          headers[Legion::Extensions::Actors::RetryPolicy::RETRY_COUNT_HEADER] = new_count

          # Confirm on a publisher channel so a failed retry cannot retire
          # the consumer before the original delivery is settled.
          envelope = {
            routing_key:      @queue.name,
            headers:          headers,
            content_type:     metadata&.content_type,
            content_encoding: metadata&.content_encoding,
            message_id:       metadata&.message_id,
            correlation_id:   metadata&.correlation_id,
            reply_to:         metadata&.reply_to,
            persistent:       true,
            mandatory:        true
          }
          Legion::Transport::Publisher.publish!(exchange: transport_channel.default_exchange, payload: payload, envelope: envelope)
          true
        rescue Legion::Transport::PublishRejected, Legion::Transport::PoolClosed, Legion::Transport::PoolTimeout,
               Legion::Transport::ClusterUnavailable, IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: :republish_subscription, lex: lex_name)
          false
        end
      end
    end
  end
end
