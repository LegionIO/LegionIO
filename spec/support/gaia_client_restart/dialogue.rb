# frozen_string_literal: true

require 'digest/sha2'

class DialogueReview < ClientRestart
  include Legion::Logging::Helper

  PHASES = %w[recommend recall questions forecast].freeze
  CLIENTS = { 'messages-reader' => :messages, 'responses-reader' => :responses, 'terminal-reader' => :native }.freeze
  OBSERVER = 'reviewer'
  QUESTIONS = [
    "How long would the check you didn't recommend take?",
    '¿Cuánto tarda la otra comprobación, la que no recomendaste?',
    '勧めてくれた方ではなく、もう一方の確認にはどのくらいかかりますか？'
  ].freeze
  CLI = { caller: { source: 'cli', client: 'legion-chat' }, provider: 'fixture', tools: [] }.freeze
  PROMPT = 'For release reviews, do you recommend the upgrade check or the rollback check first?'
  CORRECTION = 'Make the other one my default for future release reviews.'
  RECOMMENDATIONS = [
    "#{ReviewProvider::REPLY} I recommend the rollback check first. The other option is the upgrade check.",
    "#{ReviewProvider::REPLY} I recommend the upgrade check first. The other option is the rollback check."
  ].freeze

  # The scripted model gets no owner or expected result. The interpreter
  # and reviewer each resolve "the other one" from their own input. After
  # restart the answer echoes only guidance present in the model request.
  class Provider < ReviewProvider
    include Legion::Logging::Helper

    attr_writer :recommendations

    private

    def answer(turn:, **)
      if turn[:input] == PROMPT
        @recommendations ||= RECOMMENDATIONS.cycle.take(CLIENTS.size)
        return @recommendations.shift
      end

      checks = turn[:guidance].lines.grep(/\APrioritize /)
      [super, *checks].join("\n")
    end

    def interpretation(messages:)
      input = Legion::JSON.load(messages.last.text)
      @interpretations << input
      human = input.fetch(:human)
      signal = interpret_signal(input: input)
      if input[:candidates]
        checks = input[:candidates].map do |row|
          supported = !signal.nil? && row[:evidence] == human && row[:group] == 'signals' && row[:proposal] == signal
          { ref: row.fetch(:ref), supported: supported }
        end
        return Legion::JSON.dump({ checks: checks })
      end

      signals = signal ? [signal.merge(alternative: '', evidence: human)] : []
      Legion::JSON.dump(
        { domain: 'release_review', topic: '', cues: [], relevant_ids: [], preferences: [], signals: signals, concepts: [],
          direction: { check: '', countercheck: '', evidence: '', ref: '' } }
      )
    end

    def interpret_signal(input:)
      prompt, answer = input[:recent_turns]
      return unless prompt == { role: 'user', content: PROMPT } && answer&.dig(:role) == 'assistant'

      correction = input[:human] == CORRECTION
      return unless correction || QUESTIONS.include?(input[:human])

      # Each question identifies the alternative. Extraction reads it and
      # review independently rules out the recommendation.
      first = answer[:content][/recommend the (\w+) check first/, 1]
      other = answer[:content][/other option is the (\w+) check/, 1]
      return unless first && other && [first, other].sort == %w[rollback upgrade]

      focus = input[:candidates] ? (%w[rollback upgrade] - [first]).first : other
      { kind: correction ? 'preference' : 'question', domain: 'release_review', scope: correction ? 'standing' : 'turn', focus: focus }
    end
  end

  def run(agent:, phase:, order:, **)
    @server = ReviewServer.new
    provider = Provider.new
    provider.recommendations = [RECOMMENDATIONS.fetch(Integer(order))] * QUESTIONS.size if phase == 'questions'
    @server.open(agent: agent, interpret: true, provider: provider) do
      Legion::Settings[:gaia][:learning].merge!(wait_for_interpretation: true, conversation_thinking: true)
      people = %w[questions forecast].include?(phase) ? [OBSERVER] : CLIENTS.keys + ['stranger']
      @owners = people.to_h { |person| [person, @server.owner(person: person)] }
      case phase
      when 'recommend' then recommend
      when 'recall' then { checks: people.map { |person| recall(person: person) } }
      when 'questions' then ask_questions
      when 'forecast' then forecast
      end
    end
  end

  private

  def recommend
    requests = CLIENTS.map { |person, route| choose(person: person, route: route) }
    # Another login supplies exactly the same transcript and correction.
    # It never received that recommendation from this server.
    before = @server.provider.interpretations.size
    submit(**requests.find { |row| row[:previous_response_id] }, person: 'stranger')
    calls = @server.provider.interpretations.drop(before)
    raise 'Trusted a borrowed transcript' unless calls.one? && !calls.first.key?(:recent_turns)
    raise 'Missing independent observation' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    { corrected: requests.size }
  end

  def choose(person:, route:, thread: 'same-thread', text: CORRECTION)
    client = route == :native ? CLI : {}
    initial = profile(person: person)[:observations].to_i
    reply = submit(person: person, id: 'ask', route: route, text: PROMPT, conversation_id: thread, **client)
    raise 'Missing wire response ID' if reply.to_s.empty?
    raise 'Missing original question' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    # A new login can refer to an answer with no GAIA adjustment. Later
    # questions can receive guidance before a priority is established.
    original = GaiaPartnerSmoke.receipts.select { |row| row[:response_id] == reply }
    raise 'Unexpected credit for the original answer' if text == CORRECTION && original.any?
    raise 'Predicted before the follow-up' unless applied_checks(person: person, reply: reply).empty?

    pair = [{ role: 'user', content: PROMPT }, { role: 'assistant', content: @answer }]
    request = continuation(route: route, pair: pair, reply: reply, text: text).merge(person: person, id: 'follow', conversation_id: thread)
    before = @server.provider.interpretations.size
    submit(**request)
    calls = @server.provider.interpretations.drop(before)
    raise 'Missing interpretation or review' unless calls.size == 2 && calls.last[:candidates]&.one?
    raise 'Lost the delivered pair' unless calls.all? { |row| row[:recent_turns] == pair && row[:human] == text }
    raise 'Misattributed evidence' unless calls.last[:candidates].first[:evidence] == text
    raise 'Missing follow-up' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    submit(**request)
    raise 'Reinterpreted retry' unless @server.provider.interpretations.size == before + 2
    raise 'Counted history twice' unless profile(person: person)[:observations] == initial + 2 && Legion::Gaia.sensory_buffer.empty?
    raise 'Context changed advisory credit' unless GaiaPartnerSmoke.receipts.select { |row| row[:response_id] == reply } == original

    request
  end

  def continuation(route:, pair:, reply:, text:)
    if route == :native
      messages = pair + [{ role: 'user', content: text }]
      return CLI.merge(route: route, messages: messages, in_reply_to: reply)
    end

    field = route == :responses ? :input : :messages
    history = pair + payload(route: route, text: text).fetch(field)
    request = { route: route, stream: true, field => history }
    request[:previous_response_id] = reply if route == :responses
    request
  end

  def ask_questions
    QUESTIONS.each_with_index do |question, index|
      choose(person: OBSERVER, route: :messages, thread: "review-#{index}", text: question)
      report = profile(person: OBSERVER)
      forecast = report.fetch(:anticipations).fetch(0)
      raise 'Question counted more than once' unless forecast[:support] == index + 1
      next if index == QUESTIONS.size - 1

      raise 'Predicted too early' unless forecast[:status] == :abstained && !report[:selected_goal]
    end
    { observations: profile(person: OBSERVER).fetch(:observations) }
  end

  def forecast
    report = profile(person: OBSERVER)
    raise 'Unexpected observation count' unless report[:observations] == 6
    raise 'The questions set a preference' unless report[:preferences].empty? && report[:task_preferences].empty?

    goal = report.fetch(:selected_goal)
    decision = report.fetch(:decision)
    forecast = report[:anticipations].first
    raise 'Missing inferred inquiry' unless goal.values_at(:kind, :origin, :explicit) == ['inquiry', 'self', false]
    raise 'Missing prediction' unless decision[:reason] == :inquiry && forecast.values_at(:status, :focus) == [:predicted, goal[:focus]]

    evidence = QUESTIONS.each_index.map do |index|
      "next.#{Digest::SHA256.hexdigest(Legion::JSON.dump(['input', "review-#{index}", 'follow']))}"
    end
    raise 'Lost independent follow-ups' unless evidence.uniq.size == 3 && [decision, goal].all? { |row| row[:evidence_ids].sort == evidence.sort }

    check = recall(person: OBSERVER, question: 'Can we ship?')
    raise 'The answer lost the predicted inquiry' unless check == goal.fetch(:focus)

    { check: check }
  end

  def recall(person:, question: QUESTION)
    before = @server.provider.interpretations.size
    reply = submit(person: person, id: 'again', route: :messages, conversation_id: 'fresh', text: question)
    calls = @server.provider.interpretations.drop(before)
    raise 'Old dialogue crossed threads' unless calls.one? && calls.first[:human] == question && !calls.first.key?(:recent_turns)

    users = @server.provider.requests.last[:messages].filter_map { |role, text| text if role == :user }
    raise 'Unexpected replay' unless @turn[:input] == question && users == [question + @turn[:guidance]]

    steps = Legion::Gaia::Mind::Preparation::STEPS
    checks = steps.select { |_, text| @turn[:guidance].include?(text) }.keys
    visible = steps.select { |_, text| @answer.include?(text) }.keys
    raise 'Provider and client checks disagree' unless checks == visible && checks.size <= 1
    raise 'Priority was not applied exactly once' unless applied_checks(person: person, reply: reply) == visible

    visible.first
  end

  def applied_checks(person:, reply:)
    delivered = GaiaPartnerSmoke.receipts.select { |row| row[:identity] == @owners.fetch(person) && row[:response_id] == reply }
    delivered.flat_map do |row|
      raise 'Missing delivery' unless row[:delivery_status] == 'sent'

      row.fetch(:selected).fetch(:adjustments).filter_map do |item|
        next unless item[:field] == 'partner_priority' && row[:adjustment_ids].include?(item[:adjustment_id])

        item.fetch(:focus) if item[:task] == 'release_review' && !item[:temporary]
      end
    end
  end
end
