# frozen_string_literal: true

require_relative 'server'

# The only writer of human evidence is the real HTTP request path. Every
# process starts with fresh signing keys, provider and application state.
class ClientRestart
  include Legion::Logging::Helper

  ROUTES = { chat: '/v1/chat/completions', responses: '/v1/responses', messages: '/v1/messages', native: '/api/llm/inference' }.freeze
  PEOPLE = %w[reader-one reader-two].freeze
  QUESTION = 'The queue field changed. Can we ship this release?'

  def run(agent:, phase:, order:, **)
    @server = ReviewServer.new
    @server.open(agent: agent, interpret: phase == 'interpret', signed: phase != 'loopback') do
      return loopback if phase == 'loopback'

      @owners = (PEOPLE + ['stranger']).to_h { |person| [person, @server.owner(person: person)] }
      raise 'Same display name collapsed different principals' unless @owners.values.uniq.size == @owners.size

      case phase
      when 'learn' then teach(order: order)
      when 'review' then review
      when 'interpret' then interpret
      else raise 'Unknown phase'
      end
    end
  end

  private

  def profile(person:)
    Legion::Gaia.mind_report(identity: @owners.fetch(person))
  end

  def payload(route:, text:)
    case route
    when :responses then { input: [{ role: 'user', content: [{ type: 'input_text', text: text }] }] }
    when :messages then { max_tokens: 256, messages: [{ role: 'user', content: [{ type: 'text', text: text }] }] }
    else { messages: [{ role: 'user', content: text }] }
    end
  end

  def submit(person:, id:, route: :chat, text: QUESTION, **options)
    stream = options.delete(:stream) { false }
    disconnect = options.delete(:disconnect)
    body = { model: ReviewProvider::MODEL, conversation_id: 'same-thread', request_id: id, stream: stream }
    body.merge!(payload(route: route, text: text)).merge!(options).compact!
    previous = @server.provider.requests.size
    owner, response = @server.post(person: person, path: ROUTES.fetch(route), body: body, disconnect: disconnect)
    raise 'Caller identity changed' unless owner == @owners.fetch(person)
    raise "Unexpected dispatch count for #{route}" unless @server.provider.requests.size == previous + 1

    messages = @server.provider.requests.last.fetch(:messages)
    @system = messages.filter_map { |role, content| content if role == :system }.join("\n")
    return if disconnect

    raise "#{route} returned HTTP #{response.code}" unless response.code == '200'
    raise "#{route} did not return the fixture reply" unless response.body.include?(ReviewProvider::REPLY)

    wire_id(route: route, response: response, stream: stream)
  end

  def wire_id(route:, response:, stream:)
    unless stream
      json = Legion::JSON.load(response.body)
      return route == :native ? json.fetch(:data).fetch(:response_id) : json.fetch(:id)
    end

    raise "Expected SSE for #{route}" unless response['content-type'].include?('text/event-stream')

    frames = response.body.each_line.filter_map do |line|
      Legion::JSON.load(line.delete_prefix('data: ')) if line.start_with?('data: {')
    end
    case route
    when :chat
      raise 'Incomplete Chat stream' unless response.body.include?('data: [DONE]')

      frames.first.fetch(:id)
    when :messages
      raise 'Incomplete Messages stream' unless frames.last[:type] == 'message_stop'

      frames.first.fetch(:message).fetch(:id)
    when :responses then frames.find { |row| row[:type] == 'response.completed' }.fetch(:response).fetch(:id)
    when :native then frames.last.fetch(:response_id)
    end
  end

  def delivered(person:, id:, **)
    before = profile(person: person)[:observations].to_i
    response_id = submit(person: person, id: id, **)
    raise 'A human action must be learned once' unless profile(person: person).fetch(:observations) == before + 1

    identity = @owners.fetch(person)
    rows = GaiaPartnerSmoke.receipts.select { |row| row[:identity] == identity && row[:exchange_id] == id }
    raise 'Missing, duplicate or mismatched delivery' unless rows.one? && rows.first.values_at(:response_id, :delivery_status) == [response_id, 'sent']
    raise 'No guidance actually applied' if rows.first.fetch(:adjustment_ids).empty?

    tick = Legion::Gaia.heartbeat
    raise 'Wrong tick owner or action' unless tick.values_at(:identity, :exchange_id) == [identity, id] && tick.dig(:individuality, :recorded)

    response_id
  end

  def interpret
    samples = [GaiaConversationSmoke::SPANISH, GaiaConversationSmoke::FRENCH]
    PEOPLE.zip(samples).each do |person, text|
      submit(person: person, id: 'workshop', route: :messages, text: text)
      report = profile(person: person)
      fact = GaiaConversationSmoke::Model::FACTS.fetch(text)
      raise 'Missing grounded interpretation' unless report[:observations] == 1 && report.fetch(:concepts).map { |row| row[:topic] } == [fact[2]]
      raise 'Interpreted turn was not recorded' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)
    end
    requests = @server.provider.interpretations
    raise 'Unexpected recursive call or history leak' unless requests.map { |row| row[:human] } == samples && requests.all? { |row| row[:prior].empty? }

    { interpreted: requests.size }
  end

  def loopback
    require 'legion/identity/process'
    Legion::Identity::Process.bind!(nil, { id: 'local-test', canonical_name: 'local-reader', kind: :human, source: :local })
    person = 'local-reader'
    @owners = { person => @server.owner(person: person) }
    raise 'Unexpected loopback principal' unless @owners[person] == 'system:local-reader'

    # The built-in CLI sends a system prefix and a conversation ID, without a
    # per-turn request ID. Its generated follow-up is not a human action.
    history = [{ role: 'system', content: 'Check a proposed release.' }, { role: 'user', content: 'I prefer short answers.' }]
    body = { messages: history, model: ReviewProvider::MODEL, provider: 'fixture', tools: [],
             caller: { source: 'cli', client: 'legion-chat' }, conversation_id: 'local-thread' }
    _, response = @server.post(person: person, path: ROUTES.fetch(:native), body: body)
    raise 'Loopback CLI failed' unless response.code == '200'
    raise 'Loopback history not recorded' unless profile(person: person).dig(:preferences, 'verbosity') == 'concise'

    reply = Legion::JSON.load(response.body).fetch(:data)
    raise 'Lost CLI delivery' unless GaiaPartnerSmoke.receipts.map { |row| row[:response_id] } == [reply.fetch(:response_id)]
    raise 'CLI turn was not recorded' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    history << { role: 'assistant', content: reply.fetch(:content) } << { role: 'user', content: 'I prefer detailed answers.' }
    body[:caller][:source] = 'internal'
    _, response = @server.post(person: person, path: ROUTES.fetch(:native), body: body)
    raise 'Generated follow-up failed' unless response.code == '200'
    raise 'Generated follow-up taught a preference' unless profile(person: person)[:observations] == 1 && Legion::Gaia.sensory_buffer.empty?

    { loopback: true }
  end

  def teach(order:)
    histories = GaiaPartnerSmoke::HISTORIES.values
    histories = histories.reverse if order == 'swapped'
    PEOPLE.zip(histories).each do |person, history|
      raise 'Unexpected existing relationship' if profile(person: person)[:available]

      submit(person: person, id: 'unfamiliar')
      raise 'Baseline turn missing' unless profile(person: person).fetch(:observations) == 1 && Legion::Gaia.heartbeat.dig(:individuality, :recorded)
      raise 'The baseline request already had preferences' if @system.match?(/rollback|upgrade|concise|detailed/i)

      history.zip(%i[chat responses messages]).each_with_index do |(text, route), index|
        delivered(person: person, id: "past-#{index}", route: route, text: text, stream: index.odd?)
      end
      goal = profile(person: person).fetch(:selected_goal)
      raise 'Expected a self-originated prevention goal' unless goal.values_at(:kind, :origin, :explicit) == ['prevention', 'self', false]
    end
    raise 'Lost or double-counted teaching turns' unless teaching_receipts.size == 6

    { learned: 8 }
  end

  def teaching_receipts
    GaiaPartnerSmoke.receipts.select { |row| row[:exchange_id].start_with?('past-') }
  end

  def prepare
    completed = []
    Legion::Events.on('task.completed') do |event|
      completed << event if event[:runner_class] == Legion::Extensions::Agentic::Executive::Runners::Goals.name && event[:function] == 'advance'
    end
    PEOPLE.size.times do
      tick = Legion::Extensions::Tick::Runners::Tick.heartbeat
      raise 'Idle work was not queued' unless tick[:status] == :queued
      raise 'Executive did not finish' unless Legion::Dispatch.reset!(timeout: 10)
    end
    raise 'Did not complete one job per owner' unless completed.size == PEOPLE.size
  end

  def review
    raise 'Receipt history did not reload' unless teaching_receipts.size == 6

    prepare
    choices = PEOPLE.map do |person|
      report = profile(person: person)
      raise 'Personal history did not reload' unless report[:observations] == 4 && report.fetch(:preparations).one?

      preparation = report.fetch(:preparations).first
      style = report.fetch(:preferences).fetch('verbosity')
      marker = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity).fetch(style.to_sym)
      other_style = style == 'concise' ? :detailed : :concise
      other_marker = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity).fetch(other_style)
      other_check = Legion::Gaia::Mind::Preparation::STEPS.fetch(preparation[:focus] == 'rollback' ? 'upgrade' : 'rollback')
      ROUTES.each_key do |route|
        [false, true].each do |stream|
          delivered(person: person, route: route, id: "review-#{route}-#{stream}", stream: stream)
          raise "Missing first check for #{route}" unless @system.scan(preparation.fetch(:first_check)).one?
          raise "Missing style for #{route}" unless @system.scan(marker).one?
          raise "Another owner's evidence reached #{route}" if @system.include?(other_marker) || @system.include?(other_check)

          check_prompt(person: person, route: route, stream: stream)
        end
      end
      [preparation.fetch(:focus), style]
    end
    verify_isolation
    verify_correction
    { choices: choices }
  end

  def check_prompt(person:, route:, stream:)
    request = @server.provider.requests.last
    messages = request.fetch(:messages)
    raise 'The external question changed' unless messages.last == [:user, QUESTION]
    raise 'Raw history reached the model' if GaiaPartnerSmoke::HISTORIES.values.flatten.any? { |text| messages.any? { |_, input| input.include?(text) } }

    @controls ||= {}
    key = [route, stream]
    signature = request.values_at(:model, :tools)
    @controls[key] = signature if person == PEOPLE.first
    raise 'Model or tools changed across principals' unless signature == @controls.fetch(key)
  end

  def verify_isolation
    person = PEOPLE.first
    before = profile(person: person).fetch(:observations)
    count = GaiaPartnerSmoke.receipts.size
    submit(person: person, id: 'review-chat-false')
    submit(person: person, id: 'review-chat-false', text: 'I prefer long answers.')
    submit(person: person, id: 'generated', route: :native, caller: { source: 'internal', client: 'legion-chat' })
    submit(person: person, id: 'quoted', metadata: { quoted: true })
    submit(person: person, id: 'private', metadata: { gaia_private: true })
    submit(person: person, id: 'continuation', route: :responses, input: [
             { role: 'user', content: 'I prefer long answers.' },
             { type: 'function_call_output', call_id: 'tool-one', output: 'Done.' }
           ])
    raise 'A replay or tool continuation taught a new lesson' unless profile(person: person).fetch(:observations) == before
    raise 'An excluded request queued a heartbeat' unless Legion::Gaia.sensory_buffer.empty?

    raise 'An excluded request was credited' unless GaiaPartnerSmoke.receipts.size == count

    verify_interruption(person: person)

    submit(person: 'stranger', id: 'review-chat-false')
    raise 'Personalized a stranger' if @system.match?(/rollback|upgrade|concise|detailed/i) || profile(person: 'stranger').fetch(:goals).any?

    Legion::Gaia.heartbeat
  end

  # Provider accounting and human receipt confirmation have different owners.
  # Capture identifiers only, on the existing in-process transport.
  def verify_interruption(person:)
    events = Hash.new { |hash, id| hash[id] = [] }
    queue = Legion::Transport::Connection.channel.queue_declare_without_recording_topology('review-observer')
    queue.bind('llm.audit', routing_key: 'audit.prompt.chat')
    queue.bind('llm.metering', routing_key: 'metering.chat')
    consumer = queue.subscribe(manual_ack: false) do |delivery, _properties, payload|
      events[Legion::JSON.load(payload).fetch(:request_id)] << delivery.routing_key
    end
    delivered(person: person, id: 'control', stream: true)
    count = GaiaPartnerSmoke.receipts.size
    before = profile(person: person).fetch(:observations)
    submit(person: person, id: 'aborted', stream: true, disconnect: true)
    raise 'Missing observation for the interrupted real request' unless profile(person: person).fetch(:observations) == before + 1

    Legion::Gaia.heartbeat
    raise 'False delivery credit' unless GaiaPartnerSmoke.receipts.size == count
    raise 'Credited a disconnected client' if GaiaPartnerSmoke.receipts.any? { |row| row[:exchange_id] == 'aborted' }
    raise 'Missing provider attempt' unless events.keys.sort == %w[aborted control]
    raise 'Expected one prompt audit and one meter per attempt' unless events.values.all? { |types| types.sort == %w[audit.prompt.chat metering.chat] }
  ensure
    consumer&.cancel
  end

  def verify_correction
    person = PEOPLE.first
    other = PEOPLE.last
    peer = profile(person: other)
    first_check = profile(person: person).fetch(:preparations).first.fetch(:first_check)
    style = profile(person: person).fetch(:preferences).fetch('verbosity')
    link = delivered(person: person, id: 'before-correction', route: :responses, stream: true)
    text = style == 'concise' ? 'Actually, I prefer detailed answers.' : 'Actually, I prefer short answers.'
    submit(person: other, id: 'foreign', route: :responses, text: text, conversation_id: nil, previous_response_id: link)
    raise 'A foreign reply inherited the conversation' unless profile(person: other)[:observations] == peer[:observations]

    delivered(person: person, id: 'correct', route: :responses, text: text, conversation_id: nil, previous_response_id: link)
    observations = profile(person: person).fetch(:observations)
    submit(person: person, id: 'correct', route: :responses, text: text, conversation_id: nil, previous_response_id: link)
    raise 'Retried correction admitted twice' unless profile(person: person)[:observations] == observations && Legion::Gaia.sensory_buffer.empty?

    completed = GaiaPartnerSmoke.receipts.select { |row| row[:status] == 'completed' }
    raise 'Feedback attached to the wrong reply' unless completed.one? && completed.first[:response_id] == link

    delivered(person: person, id: 'after-correction')
    expected = style == 'concise' ? :detailed : :concise
    markers = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity)
    raise 'The next provider request ignored the correction' unless @system.include?(markers.fetch(expected)) && !@system.include?(markers.fetch(style.to_sym))
    raise 'A style correction changed the release focus' unless @system.include?(first_check)

    delivered(person: other, id: 'after-correction')
    raise 'A correction changed the other release check' unless @system.include?(peer.fetch(:preparations).first.fetch(:first_check))
    raise 'A correction changed the other preference' unless @system.include?(markers.fetch(peer.fetch(:preferences).fetch('verbosity').to_sym))
  end
end

if $PROGRAM_NAME == __FILE__
  result = ClientRestart.new.run(agent: ARGV.fetch(0), phase: ARGV.fetch(1), order: ARGV.fetch(2))
  $stdout.write("ACCEPTED #{Legion::JSON.dump(result)}\n")
end
