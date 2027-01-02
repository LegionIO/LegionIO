# frozen_string_literal: true

require 'legion/runner/outcome'
require 'legion/identity/request'
require 'legion/context'
require 'legion/tenant_context'

module Legion
  class API < Sinatra::Base
    module Routes
      module Tasks
        AUTHENTICATED_PRINCIPAL_SOURCES = {
          'jwt'      => :jwt,
          'kerberos' => :kerberos,
          'api_key'  => :api
        }.freeze
        AUTHENTICATION_CONTROL_FIELDS = %i[principal_source principal_authenticated].freeze
        LOCAL_OPERATION_CONTEXT_FIELDS = %i[
          principal_id principal_type originating_principal_id originating_principal_type principal_source principal_authenticated
        ].freeze
        INVALID_TASK_METADATA = Object.new.freeze

        BOUND_CONTROL_FIELDS = %i[
          task_id parent_id master_id relationship_id function_id runner_id chain_id chain_name entry_binding
          attempt_id execution_token token exchange routing_key runner_routing_key route message_type message_id
          tenant_id principal_id principal_type originating_principal_id originating_principal_type requested_by worker_id
        ].freeze
        LOCAL_OPERATION_CONTROL_FIELDS = (BOUND_CONTROL_FIELDS + AUTHENTICATION_CONTROL_FIELDS + %i[check_subtask generate_task]).freeze

        def self.registered(app)
          register_collection(app)
          register_member(app)
        end

        def self.register_collection(app)
          app.get '/api/tasks' do
            require_data!
            dataset = Legion::Data::Model::Task.order(Sequel.desc(:id))
            dataset = dataset.where(status: params[:status]) if params[:status]
            dataset = dataset.where(function_id: params[:function_id].to_i) if params[:function_id]
            json_collection(dataset)
          end

          app.post '/api/tasks' do
            Legion::Logging.debug "API: POST /api/tasks params=#{params.keys}"
            body = parse_request_body
            runner_class = body.delete(:runner_class)
            function = body.delete(:function)
            local_operation = body.delete(:local_operation)

            supplied_authentication = body.keys.map(&:to_sym) & AUTHENTICATION_CONTROL_FIELDS
            unless supplied_authentication.empty?
              halt 422, json_error('invalid_task_metadata', 'Request authentication metadata is supplied by the platform', status_code: 422)
            end
            unless local_operation.nil? || local_operation == true
              halt 422, json_error('invalid_task_metadata', 'local_operation must be true when supplied', status_code: 422)
            end

            if runner_class.nil?
              Legion::Logging.warn 'API POST /api/tasks returned 422: runner_class is required'
              halt 422, json_error('missing_field', 'runner_class is required', status_code: 422)
            end
            if function.nil?
              Legion::Logging.warn 'API POST /api/tasks returned 422: function is required'
              halt 422, json_error('missing_field', 'function is required', status_code: 422)
            end

            result = Legion::API::Routes::Tasks.invoke_task_request(body: body, runner_class: runner_class, function: function,
                                                                    local_operation: local_operation == true, env: request.env)
            if result.equal?(INVALID_TASK_METADATA)
              halt 422, json_error('invalid_task_metadata', 'Bound task metadata is supplied by the platform', status_code: 422)
            end
            Legion::Logging.info "API: task invocation #{runner_class}##{function} status=#{result[:status]} task_id=#{result[:task_id]}"
            status_code = Legion::Runner::Outcome.http_status(result: result, success_status: 201)
            json_response(result, status_code: status_code)
          rescue Legion::Ingress::InvalidRunnerClass => e
            Legion::Logging.warn "API POST /api/tasks returned 422: #{e.message}"
            json_error('invalid_runner', e.message, status_code: 422)
          rescue StandardError => e
            Legion::Logging.error "API POST /api/tasks: #{e.class} — #{e.message}"
            json_error('execution_error', e.message, status_code: 500)
          end
        end

        def self.with_request_context(env:, verified: false)
          identity = Legion::Identity::Request.from_env(env)
          return yield({}) unless identity

          caller = identity.to_caller_hash.fetch(:requested_by)
          principal = caller[:principal_id] || caller[:id]
          session = Legion::Context::SessionContext.new(user_id: principal, metadata: { project: caller[:project] }.compact)
          metadata = { principal_id: principal, principal_type: caller[:type], originating_principal_id: principal,
                       originating_principal_type: caller[:type], tenant_id: Legion::TenantContext.current }.compact
          if verified && verified_authenticated_request?(env: env)
            metadata[:principal_source] = identity.source
            metadata[:principal_authenticated] = true
          end
          Legion::Context.with_session(session) { yield metadata }
        end

        def self.verified_authenticated_request?(env:)
          identity = Legion::Identity::Request.from_env(env)
          expected_source = AUTHENTICATED_PRINCIPAL_SOURCES[env['legion.auth_method'].to_s]
          identity.is_a?(Legion::Identity::Request) && env['legion.auth'].is_a?(Hash) &&
            expected_source && identity.source == expected_source && valid_principal_id?(identity.principal_id)
        end

        def self.invoke_task_request(body:, runner_class:, function:, env:, local_operation: false)
          declaration = Legion::Runner.declared_entry_binding(runner_class: runner_class, function: function)
          if local_operation
            return INVALID_TASK_METADATA unless valid_local_task_metadata?(body: body)
            return INVALID_TASK_METADATA unless Legion::Ingress.local_operation_entry_binding_allowed?(runner_class: runner_class, function: function)

            if verified_authenticated_request?(env: env)
              with_request_context(env: env, verified: true) do |metadata|
                run_api_task(body: body, runner_class: runner_class, function: function,
                             options: { verified_request_context: metadata.slice(*LOCAL_OPERATION_CONTEXT_FIELDS), local_operation: true })
              end
            else
              run_api_task(body: body, runner_class: runner_class, function: function, options: { local_operation: true })
            end
          elsif declaration.is_a?(Hash) && declaration[:required] == true
            return INVALID_TASK_METADATA unless valid_bound_task_metadata?(body: body)

            with_request_context(env: env) do |metadata|
              run_api_task(body: body, runner_class: runner_class, function: function, options: { metadata: metadata })
            end
          elsif verified_authenticated_request?(env: env)
            with_request_context(env: env, verified: true) do |metadata|
              run_api_task(body: body, runner_class: runner_class, function: function,
                           options: { metadata: metadata, verified_request_context: metadata })
            end
          else
            run_api_task(body: body, runner_class: runner_class, function: function)
          end
        end

        def self.run_api_task(body:, runner_class:, function:, options: {})
          Legion::Ingress.run(
            payload: body, runner_class: runner_class, function: function.to_sym,
            source: 'api', check_subtask: body.fetch(:check_subtask, true),
            generate_task: body.fetch(:generate_task, true), verified_request_context: options[:verified_request_context],
            local_operation: options[:local_operation] == true, **options.fetch(:metadata, {})
          )
        end

        def self.valid_bound_task_metadata?(body:)
          overridden = body.keys.map(&:to_sym) & BOUND_CONTROL_FIELDS
          payload_binding = body[:payload].is_a?(Hash) && body[:payload][:entry_binding].is_a?(Hash)
          overridden.empty? && !payload_binding
        end

        def self.valid_local_task_metadata?(body:)
          overridden = body.keys.map(&:to_sym) & LOCAL_OPERATION_CONTROL_FIELDS
          payload_binding = body[:payload].is_a?(Hash) && body[:payload][:entry_binding].is_a?(Hash)
          overridden.empty? && !payload_binding
        end

        def self.register_member(app)
          app.get '/api/tasks/:id' do
            require_data!
            task = find_or_halt(Legion::Data::Model::Task, params[:id])
            data = task.values

            if defined?(Legion::Data) && Legion::Data.connection.table_exists?(:metering_records)
              metering = Legion::Data.connection[:metering_records].where(task_id: params[:id].to_i)
              if metering.any?
                data[:metering] = {
                  total_tokens:    metering.sum(:total_tokens) || 0,
                  input_tokens:    metering.sum(:input_tokens) || 0,
                  output_tokens:   metering.sum(:output_tokens) || 0,
                  thinking_tokens: metering.sum(:thinking_tokens) || 0,
                  total_calls:     metering.count,
                  avg_latency_ms:  metering.avg(:latency_ms)&.round(1) || 0,
                  provider:        metering.select_map(:provider).uniq,
                  model:           metering.select_map(:model_id).uniq
                }
              end
            end

            json_response(data)
          end

          app.delete '/api/tasks/:id' do
            require_data!
            task = find_or_halt(Legion::Data::Model::Task, params[:id])
            task.delete
            Legion::Logging.info "API: deleted task #{params[:id]}"
            json_response({ deleted: true })
          end

          app.get '/api/tasks/:id/logs' do
            require_data!
            find_or_halt(Legion::Data::Model::Task, params[:id])
            logs = Legion::Data::Model::TaskLog.where(task_id: params[:id].to_i).order(Sequel.desc(:id))
            json_collection(logs)
          end
        end

        class << self
          def valid_principal_id?(value)
            value.is_a?(String) && value.valid_encoding? && !value.strip.empty? && value.bytesize <= 512 && !value.match?(/[[:cntrl:]]/)
          end
          private :register_collection, :register_member, :valid_principal_id?
        end
      end
    end
  end
end
