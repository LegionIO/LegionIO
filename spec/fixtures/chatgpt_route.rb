# frozen_string_literal: true

require 'legion/json'
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_partner_smoke')

abort 'Expected a disposable ChatGPT home' unless File.identical?(Dir.home, Dir.pwd) && File.basename(Dir.pwd).start_with?('legion-chatgpt-cli-')

# Run in a fresh process after the CLI has saved a synthetic device login.
# Retain the host's alternate offering to catch unintended route fallback.
class ChatgptRoute
  include GaiaPartnerSmoke

  MODEL = 'gpt-6.3-astra'
  INSTANCE = 'personal'

  def run
    settings = { max_output_tokens: nil, prompt_caching: { cache_system_prompt: false, cache_conversation: false } }
    File.write('llm.json', Legion::JSON.dump({ llm: settings, extensions: { llm: { ssl: { verify: true } } } }))
    with_host(agent: 'astra-fixture') do
      publish_subscription
      inventory = @rack.get("/api/llm/models/#{MODEL}", headers(token: @human))
      offerings = Legion::JSON.load(inventory.body).fetch(:data).fetch(:offerings)
      raise 'Missing published subscription' unless offerings.any? { |item| item.values_at(:provider_family, :provider_instance) == ['openai', INSTANCE] }

      pins = { 'HTTP_X_LEGION_PROVIDER' => 'openai', 'HTTP_X_LEGION_INSTANCE' => INSTANCE, 'HTTP_X_LEGION_MODEL' => MODEL }
      responses = { model: 'legionio', input: 'Test Responses', stream: true }
      completions = { model: 'legionio-completions', messages: [{ role: 'user', content: 'Test Completions' }] }
      stream = send_request('/v1/responses', responses, pins)
      raise 'Incomplete subscription stream' unless stream.body.include?('event: response.completed')

      chat = send_request('/v1/chat/completions', completions, pins)
      raise 'Wrong Chat Completions response' unless Legion::JSON.load(chat.body).dig(:choices, 0, :message, :content) == 'synthetic reply'

      omp = responses.merge(model: 'legionio-responses', input: 'Test OMP', stream: false)
      reply = send_request('/v1/responses', omp, pins)
      raise 'Wrong Responses model' unless Legion::JSON.load(reply.body).fetch(:model) == MODEL

      send_request('/v1/responses', omp.merge(max_output_tokens: 50), pins, rejection: 'max_tokens')
      send_request('/v1/responses', responses, pins.merge('HTTP_X_LEGION_INSTANCE' => 'absent'), rejection: 'explicit pin')
      raise 'Unexpected subscription dispatch count' unless @calls == 3
    end
    puts 'PASS subscription routing'
  end

  private

  def publish_subscription
    require 'legion/extensions/llm/openai'
    require 'legion/extensions/llm/openai/runners/discovery'
    @calls = 0
    network = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.get('/backend-api/codex/models') do |env|
        raise 'Unexpected account' unless env.request_headers['ChatGPT-Account-Id'] == 'fixture-cli-account'

        models = [{ slug: MODEL, context_window: 272_000, supports_tools: true }]
        [200, { 'Content-Type' => 'application/json' }, Legion::JSON.dump({ models: models })]
      end
      stub.post('/backend-api/codex/responses') { |env| completion(env) }
    end
    transport = Module.new do
      define_method(:initialize) do |*args, **keywords|
        super(*args, **keywords)
        connection.connection.adapter(:test, network)
      end
    end
    Legion::Extensions::Llm::Openai::Chatgpt::Provider.prepend(transport)
    Legion::Extensions::Llm::Openai::Runners::Discovery.reconcile_instances
  end

  def completion(env)
    @calls += 1
    body = Legion::JSON.load(env.body)
    raise 'Wrong upstream request' unless body.values_at(:model, :stream, :store) == [MODEL, true, false]
    raise 'Wrong upstream account' unless env.request_headers['ChatGPT-Account-Id'] == 'fixture-cli-account'

    output = [{ type: 'message', id: "msg_#{@calls}", role: 'assistant', content: [{ type: 'output_text', text: 'synthetic reply' }] }]
    response = { id: "resp_#{@calls}", model: MODEL, status: 'completed', output: output, usage: { input_tokens: 7, output_tokens: 3, total_tokens: 10 } }
    event = Legion::JSON.dump({ type: 'response.completed', response: response })
    env.request.on_data.call("data: #{event}\n\n", event.bytesize, nil)
    [200, { 'Content-Type' => 'text/event-stream' }, '']
  end

  def send_request(path, body, pins, rejection: nil)
    options = headers(token: @human).merge(pins).merge('CONTENT_TYPE' => 'application/json', input: Legion::JSON.dump(body))
    result = @rack.post(path, options)
    if rejection
      raise 'Expected a routing or control error' unless result.status == 400 && result.body.include?(rejection)
    else
      raise "Missing subscription reply on #{path}" unless result.ok? && result.body.include?('synthetic reply')
    end
    result
  end
end

ChatgptRoute.new.run
