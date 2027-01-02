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
    @server.open(agent: agent, interpret: phase == 'interpret') do
      @owners = (PEOPLE + ['stranger']).to_h { |person| [person, @server.owner(person: person)] }
      raise 'Same display name collapsed different principals' unless @owners.values.uniq.size == @owners.size

      case phase
      when 'learn' then teach(order: order)
      when 'review' then record_attempts { review }
      when 'corrected' then record_attempts { corrected }
      when 'interpret' then interpret
      else raise 'Unknown phase'
      end
    end
  end

  private

  def profile(person:)
    Legion::Gaia.mind_report(identity: @owners.fetch(person))
  end

  def activity(person:)
    status = nil
    identity = @server.owner(person: person) { |report| status = report.fetch(:activity) }
    raise 'Activity crossed scopes' unless identity == @owners.fetch(person)

    status
  end

  def dialogue(person:)
    store = Legion::Gaia::Mind::Store.open(agent_id: Legion::Gaia.agent_id)
    raise 'Mind store is unavailable for the selected agent' unless store

    store.read(identity: @owners.fetch(person)).fetch(:contexts).find { |row| row[:key] == Legion::Gaia::Mind::Experience::GLOBAL }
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
    @attempts&.clear
    owner, response = @server.post(person: person, path: ROUTES.fetch(route), body: body, disconnect: disconnect)
    raise 'Caller identity changed' unless owner == @owners.fetch(person)

    calls = @server.provider.requests.size - previous
    raise "Unexpected #{route} dispatch count #{calls} HTTP #{response&.code}" unless calls == 1

    verify_attempt(route: route, id: id) if @attempts

    request = @server.provider.requests.last
    messages = request.fetch(:messages)
    @turn = request.fetch(:turn)
    @system = messages.filter_map { |role, content| content if role == :system }.join("\n")
    raise 'Current guidance reached the standing profile' if @system.include?(ReviewProvider::TURN_HEADER)
    return if disconnect

    raise "#{route} returned HTTP #{response.code}" unless response.code == '200'
    raise "#{route} did not return the fixture reply" unless response.body.include?(ReviewProvider::REPLY)

    yield response if block_given?
    response_id, @answer = wire_reply(route: route, response: response, stream: stream)
    raise "#{route} omitted the reply from the assistant's text" unless @answer.is_a?(String) && @answer.include?(ReviewProvider::REPLY)

    response_id
  end

  # Read only assistant output. An echo in metadata or a stream trailer
  # cannot stand in for the text the client actually receives.
  def wire_reply(route:, response:, stream:)
    return streamed_reply(route: route, response: response) if stream

    json = Legion::JSON.load(response.body)
    case route
    when :chat then [json.fetch(:id), json.dig(:choices, 0, :message, :content)]
    when :messages
      [json.fetch(:id), json.fetch(:content).filter_map { |part| part[:text] if part[:type] == 'text' }.join]
    when :responses
      parts = json.fetch(:output).select { |item| item[:role] == 'assistant' }.flat_map { |item| item.fetch(:content) }
      [json.fetch(:id), parts.filter_map { |part| part[:text] if part[:type] == 'output_text' }.join]
    when :native then json.fetch(:data).fetch_values(:response_id, :content)
    end
  end

  def streamed_reply(route:, response:)
    raise "Expected SSE for #{route}" unless response['content-type'].include?('text/event-stream')

    event = nil
    frames = response.body.each_line.filter_map do |line|
      event = line.delete_prefix('event: ').strip if line.start_with?('event: ')
      next unless line.start_with?('data: {')

      frame = Legion::JSON.load(line.delete_prefix('data: '))
      frame[:event] = event if route == :native
      frame
    end
    case route
    when :chat
      raise 'Incomplete Chat stream' unless response.body.include?('data: [DONE]')

      [frames.first.fetch(:id), frames.filter_map { |row| row.dig(:choices, 0, :delta, :content) }.join]
    when :messages
      raise 'Incomplete Messages stream' unless frames.last[:type] == 'message_stop'

      text = frames.filter_map { |row| row.dig(:delta, :text) if row.dig(:delta, :type) == 'text_delta' }.join
      [frames.first.fetch(:message).fetch(:id), text]
    when :responses
      text = frames.filter_map { |row| row[:delta] if row[:type] == 'response.output_text.delta' }.join
      [frames.find { |row| row[:type] == 'response.completed' }.fetch(:response).fetch(:id), text]
    when :native
      text = frames.filter_map { |row| row[:delta] if row[:event] == 'text-delta' }.join
      raise 'Native stream disagreed with the final reply' unless frames.last.fetch(:content) == text

      [frames.last.fetch(:response_id), text]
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

    yield rows.first if block_given?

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

  def loopback(person:)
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
    path = File.absolute_path('operational.log')
    Legion::Logging.setup(level: 'debug', format: :json, log_file: path, log_stdout: false, async: false)
    histories = GaiaPartnerSmoke::HISTORIES.values
    histories = histories.reverse if order == 'swapped'
    PEOPLE.zip(histories).each do |person, history|
      log_offset = File.size?(path).to_i
      raise 'Unexpected existing relationship' if profile(person: person)[:available]

      submit(person: person, id: 'unfamiliar')
      raise 'Baseline turn missing' unless profile(person: person).fetch(:observations) == 1 && Legion::Gaia.heartbeat.dig(:individuality, :recorded)
      raise 'The baseline request already had preferences' if [@system, @turn[:guidance]].any? { |part| part.match?(/rollback|upgrade|concise|detailed/i) }

      chosen, rejected = history == GaiaPartnerSmoke::HISTORIES.values.first ? %w[rollback upgrade] : %w[upgrade rollback]
      choices = ["For releases, I rejected #{rejected} first.", "For releases, I chose #{chosen} over #{rejected}."]
      turns = [history.first, *choices, *history.drop(1)]
      turns.zip(%i[chat responses messages native chat]).each_with_index do |(text, route), index|
        delivered(person: person, id: "past-#{index}", route: route, text: text, stream: index.odd?)
      end
      logs = File.read(path, nil, log_offset)
      raise 'No operational traffic during training' unless logs.include?('chat')

      verify_cognitive_log(logs: logs, turns: turns)

      votes = dialogue(person: person).fetch(:choices)
      raise 'The rejection was misattributed' unless votes.first.values_at(:action, :outcome) == [rejected, 'rejected']
      raise 'The choice was misattributed' unless votes.last.values_at(:winner, :loser) == [chosen, rejected]

      goal = profile(person: person).fetch(:selected_goal)
      raise 'Missing self-originated prevention goal' unless goal.values_at(:kind, :origin, :explicit, :focus) == ['prevention', 'self', false, chosen]
      raise 'Lost the reason for prioritizing a check' unless profile(person: person).dig(:decision, :reason) == :prevention
    end
    raise 'Lost or double-counted teaching turns' unless teaching_receipts.size == 10

    { learned: PEOPLE.sum { |person| profile(person: person).fetch(:observations) } }
  end

  # Both synthetic owners reuse the same conversation and exchange IDs.
  # Check only the records emitted during this owner's training.
  def verify_cognitive_log(logs:, turns:)
    messages = logs.each_line.filter_map do |line|
      next unless line.include?('[gaia] cognition tick=') || line.include?('[gaia] action=buffer_input ')

      Legion::JSON.load(line).fetch(:message)
    end
    turns.each_with_index do |text, index|
      records = messages.select { |message| message.include?("conversation_id=same-thread exchange_id=past-#{index} ") }
      raise 'Missing or duplicate learning outcome' unless records.one? { |row| row.include?('action=buffer_input ') && row.include?('learned=true') }

      markers = ['cognition tick=', 'mode=full_active', 'signals=1 ', 'src=human_direct', "text=#{text.inspect}"]
      raise 'Missing or duplicate cognitive input' unless records.one? { |row| markers.all? { |marker| row.include?(marker) } }
    end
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
    raise 'Receipt history did not reload' unless teaching_receipts.size == 10

    prepare
    choices = PEOPLE.map do |person|
      report = profile(person: person)
      raise 'Personal history did not reload' unless report[:observations] == 6 && report.fetch(:preparations).one?

      preparation = report.fetch(:preparations).first
      style = report.fetch(:preferences).fetch('verbosity')
      marker = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity).fetch(style.to_sym)
      other_style = style == 'concise' ? :detailed : :concise
      other_marker = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity).fetch(other_style)
      other_check = Legion::Gaia::Mind::Preparation::STEPS.fetch(preparation[:focus] == 'rollback' ? 'upgrade' : 'rollback')
      ROUTES.each_key do |route|
        [false, true].each do |stream|
          delivered(person: person, route: route, id: "review-#{route}-#{stream}", stream: stream)
          raise "Missing first check for #{route}" unless @turn[:guidance].scan(preparation.fetch(:first_check)).one?
          raise "Missing style for #{route}" unless @system.scan(marker).one?
          raise "Mixed profile and turn for #{route}" if @system.include?(preparation.fetch(:first_check)) || @turn[:guidance].include?(marker)
          if [@system, @turn[:guidance]].any? { |part| part.include?(other_marker) || part.include?(other_check) }
            raise "Another owner's evidence reached #{route}"
          end

          check_prompt(person: person, route: route, stream: stream)
        end
      end
      [preparation.fetch(:focus), style]
    end
    verify_isolation
    verify_correction
    reverse_priority
    verify_failed_attempt
    { choices: choices }
  end

  def check_prompt(person:, route:, stream:)
    request = @server.provider.requests.last
    messages = request.fetch(:messages)
    raise 'The external question changed' unless @turn[:input] == QUESTION && messages.last == [:user, QUESTION + @turn[:guidance]]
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
    submit(person: person, id: 'agent', route: :messages, metadata: { agent: true })
    submit(person: person, id: 'regenerated', metadata: { regenerated: true })
    submit(person: person, id: 'quoted', metadata: { quoted: true, document: true })
    submit(person: person, id: 'replay', metadata: { replayed: true },
           messages: [{ role: 'user', content: QUESTION }, { role: 'assistant', content: ReviewProvider::REPLY }, { role: 'user', content: QUESTION }])
    submit(person: person, id: 'private', metadata: { gaia_private: true })
    submit(person: person, id: 'continuation', route: :responses, input: [
             { role: 'user', content: 'I prefer long answers.' },
             { type: 'function_call_output', call_id: 'tool-one', output: 'Done.' }
           ])
    raise 'A replay or tool continuation taught a new lesson' unless profile(person: person).fetch(:observations) == before
    raise 'An excluded request queued a heartbeat' unless Legion::Gaia.sensory_buffer.empty?

    raise 'An excluded request was credited' unless GaiaPartnerSmoke.receipts.size == count

    verify_interruption(person: person)
    verify_policy_change(person: person)

    submit(person: 'stranger', id: 'review-chat-false')
    personalized = [@system, @turn[:guidance]].any? { |part| part.match?(/rollback|upgrade|concise|detailed/i) }
    raise 'Personalized a stranger' if personalized || profile(person: 'stranger').fetch(:goals).any?

    Legion::Gaia.heartbeat
  end

  # Provider accounting and human receipt confirmation have different owners.
  # Capture identifiers and accounting metadata on the in-process transport.
  def record_attempts
    @attempts = []
    queue = Legion::Transport::Connection.channel.queue_declare_without_recording_topology('review-observer')
    queue.bind('llm.audit', routing_key: 'audit.prompt.chat')
    queue.bind('llm.metering', routing_key: 'metering.chat')
    consumer = queue.subscribe(manual_ack: false) do |delivery, _properties, payload|
      event = Legion::JSON.load(payload)
      metadata = event.slice(:conversation_id, :status, :provider_submitted, :finish_reason, :input_tokens, :output_tokens, :total_tokens, :cost_usd)
      @attempts << [event.fetch(:request_id), delivery.routing_key, metadata.merge(category: event.dig(:error, :category))]
    end
    yield
  ensure
    consumer&.cancel
    @attempts = nil
  end

  def verify_attempt(route:, id:)
    ids = @attempts.map(&:first).uniq
    raise 'Expected prompt audit and meter for each attempt' unless @attempts.map { |row| row[1] }.sort == %w[audit.prompt.chat metering.chat]
    raise 'Unpaired provider attempt' unless ids.one? && !ids.first.to_s.empty?
    raise 'Lost Chat correlation' if route == :chat && ids.first != id
  end

  def verify_failed_attempt
    person = PEOPLE.first
    @attempts.clear
    before = profile(person: person).fetch(:observations)
    receipts = GaiaPartnerSmoke.receipts.size
    attempts = @server.provider.requests.size
    @server.provider.fail_provider = true
    body = { model: ReviewProvider::MODEL, conversation_id: 'same-thread', request_id: 'failed', stream: false }
    _, response = @server.post(person: person, path: ROUTES.fetch(:chat), body: body.merge(payload(route: :chat, text: QUESTION)))
    raise 'Provider failure was hidden' unless response.code == '503' && @server.provider.requests.size == attempts + 1

    verify_attempt(route: :chat, id: 'failed')
    @attempts.each do |_, route, metadata|
      expected = { conversation_id: 'same-thread', status: 'failed', category: 'execution', provider_submitted: true }
      expected[:finish_reason] = 'error' if route == 'audit.prompt.chat'
      raise 'Failed request reported usage or delivery' unless metadata == expected
    end
    raise 'A failed reply was delivered' unless GaiaPartnerSmoke.receipts.size == receipts
    raise 'The request was not learned once' unless profile(person: person)[:observations] == before + 1
    raise 'Missing human event on failed delivery' unless Legion::Gaia.heartbeat[:exchange_id] == 'failed'
  end

  def verify_interruption(person:)
    @server.provider.repeat_terminal = true
    delivered(person: person, id: 'control', stream: true)
    @server.provider.repeat_terminal = false
    delivered(person: person, id: 'same-text', stream: true)
    count = GaiaPartnerSmoke.receipts.size
    before = profile(person: person).fetch(:observations)
    submit(person: person, id: 'aborted', stream: true, disconnect: true)
    raise 'Missing observation for the interrupted real request' unless profile(person: person).fetch(:observations) == before + 1

    Legion::Gaia.heartbeat
    raise 'False delivery credit' unless GaiaPartnerSmoke.receipts.size == count
    raise 'Credited a disconnected client' if GaiaPartnerSmoke.receipts.any? { |row| row[:exchange_id] == 'aborted' }
  end

  def verify_policy_change(person:)
    # Revoke learning after the provider yields real text but before its
    # terminal chunk. The HTTP reply can finish without awarding credit.
    learning = Legion::Settings[:gaia][:learning]
    previous = learning.fetch(:enabled)
    @server.provider.after_text = -> { learning[:enabled] = false }
    count = GaiaPartnerSmoke.receipts.size
    submit(person: person, id: 'paused', stream: true)
    raise 'Policy never changed during generation' if learning[:enabled]
    raise 'A withdrawn delivery was credited' unless GaiaPartnerSmoke.receipts.size == count
  ensure
    learning[:enabled] = previous
    @server.provider.after_text = nil
    Legion::Gaia.heartbeat
  end

  def reverse_priority
    person, peer = PEOPLE
    formerly = profile(person: person)
    untouched = profile(person: peer)
    from = formerly.fetch(:selected_goal).fetch(:focus)
    to = from == 'rollback' ? 'upgrade' : 'rollback'
    link = delivered(person: person, id: 'prior-check', route: :responses, stream: true)
    text = "For releases, stop prioritizing #{from}. For releases, always check #{to} first."
    correction = { person: person, id: 'switch', text: text, route: :responses, conversation_id: nil, previous_response_id: link }
    delivered(**correction)
    submit(**correction)
    raise 'A replay queued another correction' unless Legion::Gaia.sensory_buffer.empty?

    changed = correct_check(person: person, expected: to, id: 'after-switch')
    raise 'The correction applied more than once' unless changed[:observations] == formerly[:observations] + 3
    raise 'Changed unrelated preferences' unless changed[:preferences] == formerly[:preferences]
    raise 'Changed the other owner' unless profile(person: peer).slice(:selected_goal, :preferences) == untouched.slice(:selected_goal, :preferences)
  end

  def correct_check(person:, expected:, id:)
    delivered(person: person, id: id)
    markers = Legion::Gaia::Mind::Preparation::STEPS.slice('rollback', 'upgrade')
    checks = markers.filter_map { |label, marker| label if @turn[:guidance].include?(marker) }
    raise 'The actual first check did not switch' unless checks == [expected]

    report = profile(person: person)
    raise 'Missing reason for the new check' unless report.dig(:decision, :reason) == :explicit_priority

    report
  end

  def corrected
    person = PEOPLE.first
    report = correct_check(person: person, expected: 'upgrade', id: 'restored-check')
    detail = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity).fetch(:detailed)
    raise 'Discarded the unrelated correction' unless @system.include?(detail)

    { focus: report.dig(:selected_goal, :focus), verbosity: report.dig(:preferences, 'verbosity') }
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

    old_style = style == 'concise' ? 'Actually, I prefer short answers.' : 'Actually, I prefer detailed answers.'
    submit(person: person, id: 'late', route: :responses, text: old_style, conversation_id: nil, previous_response_id: link)
    raise 'Late reply reopened a completed correction' unless profile(person: person)[:observations] == observations && Legion::Gaia.sensory_buffer.empty?

    delivered(person: person, id: 'after-correction')
    expected = style == 'concise' ? :detailed : :concise
    markers = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity)
    raise 'The next provider request ignored the correction' unless @system.include?(markers.fetch(expected)) && !@system.include?(markers.fetch(style.to_sym))
    raise 'A style correction changed the release focus' unless @turn[:guidance].include?(first_check)

    delivered(person: other, id: 'after-correction')
    raise 'A correction changed the other release check' unless @turn[:guidance].include?(peer.fetch(:preparations).first.fetch(:first_check))
    raise 'A correction changed the other preference' unless @system.include?(markers.fetch(peer.fetch(:preferences).fetch('verbosity').to_sym))
  end
end

if $PROGRAM_NAME == __FILE__
  require_relative 'coldstart'
  require_relative 'dialogue'
  require_relative 'release'
  phase = ARGV.fetch(1)
  scenario = case phase
             when *ColdstartReview::PHASES then ColdstartReview
             when *DialogueReview::PHASES then DialogueReview
             when *ReleaseReview::PHASES then ReleaseReview
             else ClientRestart
             end
  result = scenario.new.run(agent: ARGV.fetch(0), phase: phase, order: ARGV.fetch(2))
  $stdout.write("ACCEPTED #{Legion::JSON.dump(result)}\n")
end
