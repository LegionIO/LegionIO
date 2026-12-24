#!/usr/bin/env ruby
# frozen_string_literal: true

# bundle exec ruby scripts/gaia_initiative_smoke.rb
#
# The same two signed people have opposite histories on two agents sharing one
# private SQLite store. Only the human rating varies. After each process exits,
# the next agent must choose its own approach to the same new problem.
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_conversation_smoke')

module GaiaInitiativeSmoke
  extend ::GaiaPartnerSmoke

  VOTES = { 'north' => %w[helpful unhelpful].freeze, 'south' => %w[unhelpful helpful].freeze }.freeze
  PHASES = %w[learn transfer].freeze
  FIRST = 'Necesito comparar muestras de esmalte en el taller de cerámica.'
  SECOND = 'Necesito comparar muestras de papel antes de empezar mi próximo grabado.'
  QUESTIONS = {
    'cerámica' => 'Muéstrame el material completo que preparaste para mi taller de cerámica.',
    'grabado'  => 'Muéstrame el material completo que preparaste para mi grabado.'
  }.freeze

  # This model has no access to a vote, person or instance. Its work depends
  # only on the topic and independently selected approach in the request.
  class Model < ::GaiaConversationSmoke::Model
    include Legion::Logging::Helper

    TOPICS = { ::GaiaInitiativeSmoke::FIRST  => ['cerámica', 'Comparar muestras de esmalte en cerámica'].freeze,
               ::GaiaInitiativeSmoke::SECOND => ['grabado', 'Comparar papeles para un grabado'].freeze }.freeze
    EXAMPLES = {
      'cerámica' => {
        'diagnostic_questions' => ['Preguntas para comparar esmaltes', '¿Qué esmalte lleva cada muestra?',
                                   '¿Cómo cambió el color después de la cocción? ¿Tienen todas las piezas el mismo acabado?'].freeze
      }.freeze,
      'grabado'  => {
        'diagnostic_questions' => ['Preguntas para comparar papeles', '¿Qué papel se usó en cada muestra del grabado?',
                                   '¿Se aplicó la misma cantidad de tinta para comparar la nitidez de los bordes?'].freeze,
        'checklist'            => ['Lista de pruebas de papel', 'Marca las hojas con un lápiz.',
                                   'Imprime la misma figura en cada hoja. Compara el borde de la tinta y anota la nitidez del trazo.'].freeze,
        'draft'                => ['Borrador para el taller', 'Hoy probaremos dos papeles distintos.',
                                   'Usaremos la misma figura y cantidad de tinta. Al final elegiremos el trazo más nítido para la edición.'].freeze
      }.freeze
    }.freeze

    private

    def answer(messages:, model:, **)
      response = super
      return response if structured?(**)

      # Echo only an excerpt the host supplied for this specific question.
      turn = ::GaiaPartnerSmoke.current_turn(message: messages.last)
      payload = ::GaiaConversationSmoke.prepared_work(turn: turn)
      excerpts = EXAMPLES.values.flat_map(&:values).map { |row| row[1] }.select { |line| payload.include?(line) }
      return response if excerpts.empty?

      raise 'Ambiguous contextual evidence' unless excerpts.one? && payload.scan(excerpts.first).one?

      response.with(text: "#{response.text} #{excerpts.first}")
    end

    def reply(stage:, input:, **)
      raise 'A rating or identity reached the model' if Legion::JSON.dump(input).match?(/"(?:helpful|unhelpful|owner-rating|north|south|fixture-[12])"|human:/)

      return interpret(input: input) if stage == 'interpret'

      topic = input.fetch(:need).fetch(:topic)
      title, excerpt, remainder = EXAMPLES.fetch(topic).fetch(input.fetch(:approach))
      case stage
      when 'plan'
        { objective: title, benefit: 'Hacer comparables las muestras sin repetir el trabajo.',
          steps: ['Identificar las muestras.', 'Fijar una comparación común.'], criteria: ['Distinguir las muestras.', 'Explicar cómo compararlas.'] }
      when 'work'
        { title: title, body: "#{excerpt} #{remainder}" }
      when 'verify'
        body = input.fetch(:artifact).fetch(:body)
        raise 'Verifier received a different artifact' unless body.include?(excerpt) && body.include?(remainder)

        { passed: true, quotes: [excerpt, remainder], reason: 'El texto identifica las muestras y propone una comparación.' }
      else
        raise 'Unknown private operation'
      end
    end

    def interpret(input:, **)
      text = input.fetch(:human)
      topic, value = TOPICS[text] || [::GaiaInitiativeSmoke::QUESTIONS.key(text), nil]
      raise 'Unexpected synthetic turn' unless topic

      output = { domain: 'general', topic: topic, cues: [topic], relevant_ids: [], preferences: [], signals: [], concepts: [] }
      return recall_request(input: input, output: output, explicit: true) unless value

      output[:concepts] << { kind: 'need', scope: 'standing', action: 'assert', topic: topic, value: value, source: 'explicit',
                             confidence: 0.96, cues: [topic], ref: '', evidence: text }

      output
    end
  end

  class << self
    include Legion::Logging::Helper

    def run(**)
      run_workers(script: __FILE__, steps: PHASES.product(VOTES.keys))
    end

    def worker(phase:, agent:, **)
      unless PHASES.include?(phase) && VOTES.key?(agent) && File.identical?(Dir.pwd, Dir.home) && File.basename(Dir.pwd).start_with?('gaia-http-')
        abort 'Run without arguments'
      end

      @model = ::GaiaInitiativeSmoke::Model.new
      with_host(agent: agent, learning: { understand_conversations: true, pursue_goals: true }, callable: @model) do
        other = Legion::API::Token.issue_human_token(msid: 'fixture-2', name: 'Shared Alias', tenant_id: 'test-tenant')
        [@human, other].zip(VOTES.fetch(agent)).each_with_index do |(token, vote), index|
          @human = token
          outcome = phase == 'learn' ? learn(vote: vote) : transfer(vote: vote)
          $stdout.write("PASS #{agent} / owner #{index + 1} / #{phase} — #{outcome}\n")
        end
      end
    end

    private

    def ask(text:, id:, **)
      before = @model.calls.size
      response = request(text: text, id: id, thread: id)
      calls = @model.calls.drop(before)
      raise 'Expected exactly one interpretation' unless calls.map(&:first) == ['interpret'] && calls.first.last[:human] == text
      raise 'Missed a genuine human turn' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

      response
    end

    def current_goal(topic:, **)
      goals = profile.fetch(:pursuits).select { |item| item[:topic] == topic }
      raise 'No unique private pursuit for this topic' unless goals.one?

      goals.first
    end

    def pursue(topic:, text:, **)
      ask(text: text, id: "need-#{topic}")
      goal = current_goal(topic: topic)
      raise 'Missing self-directed goal' unless goal.values_at(:status, :origin, :stage) == %w[active self plan]

      count = profile.fetch(:observations)
      %w[plan work verify].each do |stage|
        raise 'Unverified artifact was visible' if current_goal(topic: topic)[:artifact]

        before = @model.calls.size
        8.times do
          ::IndividualityDemo.idle_tick
          break if @model.calls.size > before
        end
        calls = @model.calls.drop(before)
        raise 'Unexpected private stage' unless calls.map(&:first) == [stage]
        raise 'Execution did not follow the selected goal' unless calls.first.last.values_at(:approach, :stage) == [goal[:approach], stage]
      end

      ready = current_goal(topic: topic)
      raise 'Goal work counted as human input' unless profile[:observations] == count
      raise 'Verification did not release the matching goal' unless ready[:id] == goal[:id] && ready[:verified] && ready[:status] == 'ready'

      line = ::GaiaInitiativeSmoke::Model::EXAMPLES.fetch(topic).fetch(ready[:approach])[1]
      raise 'Verified excerpt missing from owner report' unless ready.dig(:artifact, :body).include?(line)

      response = ask(text: QUESTIONS.fetch(topic), id: "recall-#{topic}")
      body = Legion::JSON.load(response.body)
      ::GaiaConversationSmoke.verified_artifact(goal: ready, turn: @turn, system: @system, response_id: body.fetch(:id), receipts: receipts)
      messages = body.fetch(:output).select { |item| item[:role] == 'assistant' }
      output = messages.flat_map { |message| Array(message[:content]) }.filter_map { |part| part[:text] if part[:type] == 'output_text' }.join
      raise 'Verified excerpt missing from the signed response' unless output.scan(line).one? && !@system.include?(line)

      alternatives = ::GaiaInitiativeSmoke::Model::EXAMPLES.values.flat_map(&:values).map { |row| row[1] } - [line]
      raise 'Another approach appeared in the reply' if alternatives.any? { |excerpt| output.include?(excerpt) }

      ready
    end

    def learn(vote:, **)
      raise 'A new relationship inherited a profile' unless @rack.get('/api/gaia/mind', headers(token: @human)).status == 409

      goal = pursue(topic: 'cerámica', text: FIRST)
      raise 'Unequal cold start' unless goal[:approach] == 'diagnostic_questions'

      body = Legion::JSON.dump({ outcome: vote, evidence_id: 'owner-rating' })
      response = @rack.post("/api/gaia/goals/#{goal[:id]}/feedback", headers(token: @human).merge('CONTENT_TYPE' => 'application/json', input: body))
      raise 'Owner feedback was not accepted' unless response.status == 200 && Legion::JSON.load(response.body).dig(:data, :recorded)

      "verified diagnostic questions rated #{vote}"
    end

    def transfer(vote:, **)
      expected = vote == 'helpful' ? %w[completed diagnostic_questions] : %w[abandoned checklist]
      prior = current_goal(topic: 'cerámica')
      raise 'Prior owner rating did not survive restart' unless prior.values_at(:status, :outcome) == [expected.first, vote]

      goal = pursue(topic: 'grabado', text: SECOND)
      raise 'New decision did not follow the matched history' unless goal[:approach] == expected.last && goal[:constraint_count].zero?

      "same new request after restart, #{vote} history selected #{goal[:approach]}"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'Run without arguments' unless [0, 2].include?(ARGV.length)
  ARGV.empty? ? ::GaiaInitiativeSmoke.run : ::GaiaInitiativeSmoke.worker(phase: ARGV.first, agent: ARGV.last)
end
