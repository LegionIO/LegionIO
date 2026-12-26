# frozen_string_literal: true

require 'legion/exception'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/llm/settings'
require 'securerandom'
require 'digest/sha2'
require 'legion/cli/chat_command'
require 'legion/cli/connection'
require 'legion/cli/error'

require 'legion/llm/call/daemon_client'

module Legion
  module CLI
    class Chat
      # Daemon-backed chat adapter. Matches the interface that Session expects
      # from a chat object (ask, with_tools, with_instructions, on_tool_call,
      # on_tool_result, model, add_message, reset_messages!, with_model).
      #
      # All LLM inference is routed through the running daemon via
      # POST /api/llm/inference. Tool execution runs locally on the client
      # machine — the daemon returns tool_call requests and the client
      # executes them and loops.
      class DaemonChat
        include Legion::Logging::Helper

        # Minimal response-like object returned from ask.
        # Responds to the same interface Session#send_message reads.
        # Retain the four original fields in order for positional clients.
        Response = Struct.new(:content, :input_tokens, :output_tokens, :model, :model_usage) do
          def initialize(...)
            super
            return unless model_usage

            self.input_tokens = model_usage.sum { |_name, usage| usage[:input_tokens] }
            self.output_tokens = model_usage.sum { |_name, usage| usage[:output_tokens] }
          end

          def tokens
            { input_tokens: input_tokens, output_tokens: output_tokens, by_model: model_usage }
          end

          def routing
            { model: model&.id }
          end
        end

        # Minimal model object responding to .id (used by Session#model_id).
        ModelInfo = Struct.new(:id) do
          def to_s
            id.to_s
          end
        end

        # Single shared struct class for tool result objects; avoids allocating
        # an anonymous Struct class on every build_tool_result_object call.
        ToolResult = Struct.new(:content, :tool_call_id, :id)

        attr_reader :model, :conversation_id, :caller_context, :messages

        def initialize(model: nil, provider: nil, identity_token_file: nil, **)
          @model    = Legion::CLI::Chat::DaemonChat::ModelInfo.new(id: model)
          @provider = provider
          @messages = []
          @tools    = []
          @instructions = nil
          @on_tool_call   = nil
          @on_tool_result = nil
          @conversation_id = SecureRandom.uuid
          @caller_context  = { source: 'cli', client: 'legion-chat' }.freeze
          @identity_token_file = identity_token_file
          @last_response_id = nil
        end

        # Sets the system prompt. Returns self for chaining.
        def with_instructions(prompt)
          @instructions = prompt
          self
        end

        # Registers tool classes for local execution and schema forwarding.
        # Returns self for chaining.
        def with_tools(*tools)
          @tools = tools.flatten
          self
        end

        # Switches the active model. Returns self for chaining.
        def with_model(previous_id = nil, model_id: previous_id, **)
          @model = Legion::CLI::Chat::DaemonChat::ModelInfo.new(id: model_id)
          self
        end

        # Stores a tool_call callback invoked before each local tool execution.
        def on_tool_call(&block)
          @on_tool_call = block
        end

        # Stores a tool_result callback invoked after each local tool execution.
        def on_tool_result(&block)
          @on_tool_result = block
        end

        # Appends a message to the conversation history directly (used by
        # slash commands /fetch, /search, /agent, etc. that inject context).
        def add_message(role:, content: nil, **fields)
          # Only replay message fields. Restored history is never a source of
          # credentials, author identity or trusted reply correlation.
          @messages << fields.slice(:tool_calls, :tool_call_id, :name, :model_id).merge(role: role.to_s, content: content)
        end

        # Clears all conversation history (used by /clear slash command).
        def reset_messages!(**)
          @messages = []
          @conversation_id = SecureRandom.uuid
          @last_response_id = nil
          @credential_digest = nil
        end

        # RubyLLM-compatible adapters receive plain text, never a claim that
        # this request came directly from a signed-in human.
        def ask(message, **, &)
          send_turn(message: message, &)
        end

        # Sends a message through the daemon inference loop.
        # Executes any tool_calls locally and loops until the LLM stops.
        # Yields response-like chunks for streaming display (Phase 1: single chunk).
        # Returns a Response object compatible with Session#send_message.
        def send_turn(message:, human_turn: false, **, &on_chunk)
          max_rounds = Legion::Settings[:llm][:tools][:max_rounds]
          raise ArgumentError, 'llm.tools.max_rounds must be a nonnegative integer' unless max_rounds.is_a?(Integer) && max_rounds >= 0

          options = turn_options(human_turn: human_turn)
          @last_response_id = nil
          @messages << { role: 'user', content: message }
          model_usage = Hash.new { |usage, model| usage[model] = { input_tokens: 0, output_tokens: 0, requests: 0 } }

          (max_rounds + 1).times do |round|
            # A tool continuation is generated even when a person started the turn.
            origin = human_turn == true && round.zero? ? @caller_context : @caller_context.merge(source: 'internal')
            result = call_daemon_inference(caller: origin, **options)

            raise Legion::CLI::Error, 'Daemon inference error. Check the route and model permissions.' if result[:status] == :denied
            raise Legion::CLI::Error, 'Daemon inference error. Request rejected.' if result[:status] == :error
            raise Legion::CLI::Error, 'Daemon rate limit reached. Retry this turn later.' if result[:status] == :rate_limited
            raise Legion::CLI::Error, 'Daemon is unavailable' if result[:status] == :unavailable

            data = extract_data(result)
            usage = model_usage[(data[:model] || @model.id).to_s]
            usage[:input_tokens] += data[:input_tokens].to_i
            usage[:output_tokens] += data[:output_tokens].to_i
            usage[:requests] += 1

            if pending_tools?(data: data)
              raise Legion::CLI::Error, 'Daemon tool round limit reached' if round >= max_rounds

              execute_tool_calls(data[:tool_calls], data[:content])
            else
              on_chunk&.call(Legion::CLI::Chat::DaemonChat::Response.new(content: data[:content]))
              @messages << { role: 'assistant', content: data[:content] }
              @last_response_id = data[:response_id] if human_turn
              return build_response(data, model_usage: model_usage)
            end
          end
        end

        private

        def call_daemon_inference(caller:, **)
          Legion::LLM::Call::DaemonClient.inference(
            messages:        build_messages,
            tools:           build_tool_schemas,
            model:           @model.id,
            provider:        @provider,
            caller:          caller,
            conversation_id: @conversation_id,
            **
          )
        end

        def extract_data(result)
          # DaemonClient.inference returns { status:, data: { content:, tool_calls:, ... } }
          data = result[:data] || result[:body] || {}
          data.is_a?(Hash) ? data : {}
        end

        def build_messages
          msgs = []
          msgs << { role: 'system', content: @instructions } if @instructions
          msgs + @messages
        end

        def build_tool_schemas
          @tools.map do |tool|
            {
              name:        tool_name(tool),
              description: tool_description(tool),
              parameters:  tool_parameters(tool)
            }
          end
        end

        def tool_name(tool)
          if tool.respond_to?(:tool_name)
            tool.tool_name
          else
            tool.name.to_s.split('::').last.gsub(/([A-Z])/) do
              "_#{::Regexp.last_match(1).downcase}"
            end.delete_prefix('_')
          end
        end

        def tool_description(tool)
          tool.respond_to?(:description) ? tool.description : ''
        end

        def tool_parameters(tool)
          tool.respond_to?(:parameters) ? tool.parameters : {}
        end

        def pending_tools?(data:, **)
          calls = data[:tool_calls]
          return false if calls.nil? || calls == [] || data[:requires_tool_result] == false
          return false if data[:stop_reason] && data[:stop_reason].to_s != 'tool_use'
          raise Legion::CLI::Error, 'Expected a list of daemon tool calls' unless calls.is_a?(Array)

          # Legacy flat calls have no stop reason. Older native responses can
          # mix pending client actions with already executed server actions.
          nested = calls.any? { |call| call.is_a?(Hash) && (call.key?(:function) || call.key?('function')) }
          return true unless nested
          return true if data[:requires_tool_result] == true && data[:stop_reason].to_s == 'tool_use'

          raise Legion::CLI::Error, 'The daemon did not confirm client tool ownership'
        end

        def normalize_tool_call(call:, **)
          raise Legion::CLI::Error, 'Malformed daemon tool call' unless call.is_a?(Hash)

          fields = call.transform_keys(&:to_sym)
          id = fields[:id] || fields[:tool_call_id]
          raise Legion::CLI::Error, 'Missing daemon tool call ID' unless id.is_a?(String) && !id.strip.empty?

          if fields.key?(:function)
            function = fields[:function]
            unless fields[:type] == 'function' && fields[:source] == 'client' && fields[:status] == 'pending' &&
                   function.is_a?(Hash) && !fields.key?(:name)
              raise Legion::CLI::Error, 'The daemon did not confirm client tool ownership'
            end

            function = function.transform_keys(&:to_sym)
            name = function[:name]
            raise Legion::CLI::Error, 'The daemon requested an unregistered client tool' unless @tools.any? { |tool| tool_name(tool) == name }

            arguments = function[:arguments]
          else
            unless fields.fetch(:source, 'client') == 'client' && fields.fetch(:status, 'pending') == 'pending'
              raise Legion::CLI::Error, 'The daemon did not confirm client tool ownership'
            end

            name = fields[:name]
            arguments = fields.fetch(:arguments) { fields.fetch(:input, {}) }
          end
          raise Legion::CLI::Error, 'Missing daemon tool name' unless name.is_a?(String) && !name.strip.empty?

          arguments = Legion::JSON.parse(arguments) if arguments.is_a?(String)
          raise Legion::CLI::Error, 'Expected a JSON object for daemon tool arguments' unless arguments.is_a?(Hash)

          { id: id, name: name, arguments: arguments.transform_keys(&:to_sym) }
        rescue Legion::JSON::ParseError
          # The JSON exception retains the private argument string.
          raise Legion::CLI::Error, 'Invalid JSON in daemon tool arguments', cause: nil
        end

        def execute_tool_calls(tool_calls, assistant_content)
          # Validate the entire batch before callbacks or execution. Keep the
          # original assistant envelope for the native continuation.
          normalized = tool_calls.map { |call| normalize_tool_call(call: call) }
          raise Legion::CLI::Error, 'Repeated daemon tool call ID' unless normalized.uniq { |call| call[:id] }.size == normalized.size

          @messages << { role: 'assistant', content: assistant_content, tool_calls: tool_calls }

          # Fire on_tool_call callbacks immediately (serial — fast, just event emission)
          normalized.each do |tc|
            @on_tool_call&.call(build_tool_call_object(tc))
          end

          # Execute all tools in parallel, preserving original order for message replay
          results = normalized.map do |tc|
            Thread.new do
              Thread.current.report_on_exception = false
              [tc, run_tool(tc)]
            end
          end.map(&:value)

          # Collect results serially: fire callbacks and append messages in order
          results.each do |tc, result_text|
            result_obj = build_tool_result_object(result_text, tc[:id] || tc[:tool_call_id])
            @on_tool_result&.call(result_obj)

            @messages << {
              role:         'tool',
              tool_call_id: tc[:id] || tc[:tool_call_id],
              content:      result_text.to_s
            }
          end
        end

        def build_tool_call_object(tool_call)
          Struct.new(:name, :arguments, :id).new(
            name:      tool_call[:name].to_s,
            arguments: (tool_call[:arguments] || tool_call[:input] || {}).transform_keys(&:to_sym),
            id:        tool_call[:id] || tool_call[:tool_call_id]
          )
        end

        # Carries both the result content AND the originating tool_call_id so the
        # daemon-bridge-script serializer can include it in the tool-result event,
        # allowing the Interlink frontend to match results back to the correct
        # tool call by ID (rather than falling back to name-based matching which
        # breaks when multiple tools of the same type run in parallel).
        def build_tool_result_object(text, tool_call_id = nil)
          Legion::CLI::Chat::DaemonChat::ToolResult.new(text.to_s, tool_call_id, tool_call_id)
        end

        def run_tool(tool_call)
          name      = tool_call[:name].to_s
          arguments = (tool_call[:arguments] || tool_call[:input] || {}).transform_keys(&:to_sym)

          tool_class = @tools.find { |t| tool_name(t) == name }
          return "Unknown tool: #{name}" unless tool_class

          tool_class.call(**arguments)
        rescue FrozenError
          raise
        rescue Legion::CLI::Error, RuntimeError, SystemCallError, IOError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Local tool failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_tool, error_class: failure.error_class)
          end
          'Local tool failed'
        end

        def turn_options(human_turn:)
          {
            request_id:   SecureRandom.uuid,
            bearer_token: @identity_token_file && conversation_token,
            in_reply_to:  (human_turn ? @last_response_id : nil)
          }.compact
        end

        # A replacement file could belong to another user. A fresh conversation
        # is required before attaching a different credential to message history.
        def conversation_token
          token = Legion::CLI::Connection.identity_token(path: @identity_token_file)
          digest = Digest::SHA256.hexdigest(token)
          raise Legion::CLI::Error, 'Identity token changed. Start a new conversation before using it.' if @credential_digest && @credential_digest != digest

          @credential_digest = digest
          token
        end

        def build_response(data, model_usage:)
          Legion::CLI::Chat::DaemonChat::Response.new(
            content:     data[:content],
            model:       Legion::CLI::Chat::DaemonChat::ModelInfo.new(id: data[:model] || @model.id),
            model_usage: model_usage
          )
        end
      end
    end
  end
end
