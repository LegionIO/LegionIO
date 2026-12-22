# frozen_string_literal: true

require 'net/http'
require 'puma'
require 'socket'
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_conversation_smoke')
require_relative 'provider'

# A Unix socket in the private worker directory lets Puma, including its
# response_finished callbacks, own successful writes and client disconnects.
class ReviewServer
  include Legion::Logging::Helper
  include GaiaPartnerSmoke

  attr_reader :provider

  def open(agent:, interpret:, signed: true, **)
    raise 'Expected a private test home' unless File.identical?(Dir.home, Dir.pwd) && File.basename(Dir.pwd).start_with?('review-')

    @finished = Queue.new
    @signed = signed
    @provider = ReviewProvider.new
    with_host(agent: agent, learning: { understand_conversations: interpret }, auth_enabled: signed) do
      require 'legion/transport/connection'
      require 'legion/dispatch'
      require 'legion/ingress'
      require 'legion/runner'
      require 'legion/events'
      require 'legion/extensions/tick/runners/tick'
      raise 'Expected in-process transport' unless Legion::Transport::Connection.lite_mode?

      Legion::Transport::Connection.setup
      server = Puma::Server.new(self, nil, min_threads: 1, max_threads: 1)
      server.add_unix_listener('review.sock', 0o077)
      server.run
      begin
        yield
      ensure
        server.stop(true)
        Legion::Transport::Connection.shutdown
      end
    end
  end

  # Registered first, called last by Puma. Do not inspect a receipt until
  # the real application has finished handling the response.
  def call(env)
    env.fetch('rack.response_finished') << lambda do |*|
      principal = Legion::Identity::Request.from_env(env)
      @finished << principal&.to_caller_hash&.dig(:requested_by, :principal_id)
    end
    Legion::API.call(env)
  end

  def owner(person:, **)
    identity, response = send_request(person: person, request: Net::HTTP::Get.new('/api/gaia/mind'))
    raise "Owner report failed HTTP #{response.code}" unless %w[200 409].include?(response.code)

    identity
  end

  def post(person:, path:, body:, disconnect: false, **)
    request = Net::HTTP::Post.new(path, 'Content-Type' => 'application/json')
    request['Accept'] = body[:stream] ? 'text/event-stream' : 'application/json'
    request['X-Legion-Conversation-Id'] = body[:conversation_id] if body[:request_id] && body[:conversation_id]
    request['Idempotency-Key'] = body[:request_id] if body[:request_id]
    request.body = Legion::JSON.dump(body)
    send_request(person: person, request: request, disconnect: disconnect)
  end

  private

  def send_request(person:, request:, disconnect: false)
    request['Host'] = 'localhost'
    request['Connection'] = 'close'
    request['Authorization'] = "Bearer #{Legion::API::Token.issue_human_token(msid: person, name: 'Same Alias', tenant_id: 'reviews')}" if @signed
    if disconnect
      @closed = Queue.new
      @provider.after_text = -> { raise 'Disconnect barrier expired' unless @closed.pop(timeout: 10) }
    end
    response = exchange(request: request, disconnect: disconnect)
    identity = @finished.pop(timeout: 10)
    raise 'Missing authenticated human' if identity.to_s.empty?

    [identity, response]
  ensure
    @closed << true if @closed
    @provider.after_text = @closed = nil
  end

  def exchange(request:, disconnect:)
    UNIXSocket.open('review.sock') do |socket|
      io = Net::BufferedIO.new(socket, read_timeout: 10, write_timeout: 10)
      request.exec(io, '1.1', request.path)
      if disconnect
        # Drop the real client after visible SSE data but before the provider
        # can yield its terminal event. No artificial completion callbacks.
        io.readuntil(ReviewProvider::REPLY)
        socket.close
        @closed << true
        next
      end

      response = Net::HTTPResponse.read_new(io)
      response.reading_body(io, true) { response.read_body }
      response
    end
  end

  # Use this fixture directly so installation from a released gem needs no
  # sibling provider test files. The application still uses its own router.
  def configure_provider(**)
    require 'legion/extensions/llm'
    require 'legion/extensions/llm/inventory/publisher'
    require 'legion/extensions/llm/inventory/probe_coordinator'
    require 'legion/api'
    Legion::LLM::Settings.register_defaults!
    llm = Legion::Settings[:llm]
    llm.merge!(enabled: true, default_provider: :fixture, default_model: ReviewProvider::MODEL, system_baseline: nil,
               pipeline_enabled: true, pipeline_async_post_steps: false)
    llm[:api][:auth][:enabled] = @signed
    llm[:gaia][:advisory_enabled] = true
    %i[rag context_curation skills].each { |key| llm[key][:enabled] = false }
    Legion::LLM::Call::Registry.register(:fixture, @provider, metadata: { tier: :local, capabilities: %i[chat stream], default_model: ReviewProvider::MODEL })
    Legion::LLM.start
    @provider.publish!
  end
end
