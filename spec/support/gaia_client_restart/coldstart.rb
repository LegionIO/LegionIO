# frozen_string_literal: true

require 'digest/sha2'

# Only the installation has prior experience. All personal actions enter
# through the same HTTP client, translator and delivery lifecycle as the other
# restart cases. Operator approvals contain paths and revisions, never answers.
class ColdstartReview < ClientRestart
  include Legion::Logging::Helper

  PHASES = %w[loopback arrival return forget].freeze
  PRIOR_COUNT = 375
  PEOPLE = %w[reader-one reader-two silent-reader].freeze
  TOPICS = ['irrigation calendar', 'harvest inventory'].freeze
  REQUEST = 'I need a reliable irrigation calendar for the orchard every season. I need a reliable harvest inventory for the orchard every season.'
  CONFIRM = 'Yes, please consult the approved reference for my irrigation calendar.'
  WITHDRAW = 'Please forget what I told you about my irrigation calendar for the orchard.'
  CANARY = 'Private valve label 314'

  # This operator fixture is local to the new installation. The response
  # follows a selected question only if it reached the current user turn.
  class Provider < ReviewProvider
    include Legion::Logging::Helper

    attr_accessor :omit_prompt

    private

    def answer(turn:, **)
      lines = turn[:guidance].lines.map(&:strip)
      selected = lines & Legion::Gaia::VisibleGrowth::PROMPTS.values.flatten
      raise 'A single turn exposed several onboarding choices' if selected.size > 1

      omit_prompt ? super : [super, *selected].join("\n")
    end

    def interpretation(messages:)
      input = Legion::JSON.load(messages.last.text)
      @interpretations << input
      human = input.fetch(:human)
      if input[:candidates]
        checks = input[:candidates].map do |candidate|
          supported = candidate[:group] == 'clarification' && human == CONFIRM && candidate[:evidence] == human
          supported = candidate[:evidence] == human && candidate.dig(:proposal, :action) == 'forget' if human == WITHDRAW && candidate[:group] == 'concepts'
          { ref: candidate.fetch(:ref), supported: supported }
        end
        return Legion::JSON.dump({ checks: checks })
      end

      result = { domain: 'general', topic: 'orchard', cues: ['orchard'], relevant_ids: [], preferences: [], signals: [], concepts: [] }
      result[:direction] = { check: '', countercheck: '', evidence: '', ref: '' } if [REQUEST, WITHDRAW].include?(human)
      if human == REQUEST
        result[:concepts] = TOPICS.map do |topic|
          { kind: 'need', action: 'assert', scope: 'standing', topic: topic, value: "Seasonal orchard #{topic}",
            ref: '', cues: [topic], source: 'explicit', confidence: 0.99, evidence: "I need a reliable #{topic} for the orchard every season.",
            approach: '', evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
            review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
        end
      elsif human == CONFIRM && input[:clarification]
        ref = input[:clarification].fetch(:ref)
        result[:clarification] = { ref: ref, answer: 'confirmed', confidence: 0.99, evidence: human }
      elsif human == WITHDRAW
        item = input.fetch(:prior).find { |row| row[:topic] == TOPICS.first && row[:kind] == 'need' }
        ref = item.fetch(:ref)
        result[:relevant_ids] = [ref]
        result[:concepts] << { kind: 'need', action: 'forget', scope: 'standing', ref: ref, topic: '', value: '',
                               cues: [TOPICS.first], source: 'explicit', confidence: 0.99, evidence: human, approach: '',
                               evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                               review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
      end
      Legion::JSON.dump(result)
    end
  end

  def run(agent:, phase:, **)
    @arriving = phase == 'arrival'
    @signed = phase != 'loopback'
    @server = ReviewServer.new
    @server.open(agent: agent, interpret: @signed, signed: @signed, startup: method(:startup), provider: self.class::Provider.new, shared: @shared) do
      return local_owner unless @signed

      @owners = PEOPLE.to_h { |person| [person, @server.owner(person: person)] }
      raise 'Synthetic owners collided' unless @owners.values.uniq.size == PEOPLE.size
      raise 'Boot used the model' unless @server.provider.interpretations.empty? && @server.provider.requests.empty?

      exercise(phase: phase)
    ensure
      deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 10
      raise 'Coldstart actor still running' if Legion::Extensions.shutdown(deadline: deadline) == :quiescing
    end
  end

  private

  def exercise(phase:)
    case phase
    when 'arrival' then arrive
    when 'return' then resume
    when 'forget' then confirm_removal
    end
  end

  def startup(agent:, **)
    require 'legion/extensions'
    require 'legion/extensions/coldstart/helpers/bootstrap'
    require 'legion/service'
    require 'legion/api/default_settings'
    require 'legion/identity/process'
    require 'legion/transport/connection'
    raise 'Expected in-process transport' unless Legion::Transport::Connection.lite_mode?

    Legion::Transport::Connection.setup
    Legion::Settings[:gaia][:agent_id] = agent
    Legion::Settings[:api].merge!(enabled: true, bind: '127.0.0.1', auth: { enabled: @signed })
    enabled = ['lex-coldstart']
    enabled.push('lex-agentic-language', 'lex-agentic-executive') if @shared
    Legion::Settings[:extensions][:blocked] = Bundler.load.specs.map(&:name).grep(/\Alex-/) - enabled
    Legion::Settings[:extensions][:coldstart].merge!(imprint_entropy_baseline: 2, imprint_ramp_length: 1)
    Legion::Identity::Process.bind!(nil, { id: 'local-test', canonical_name: 'local-reader', kind: :human, source: :local })
    install_history if @arriving
    service = Legion::Service.allocate
    service.instance_variable_set(:@gaia_requested, true)
    service.instance_variable_set(:@api_enabled, true)
    service.setup_gaia
    completed = Queue.new
    Legion::Events.on('task.completed') do |event|
      completed << event if event[:runner_class] == 'Legion::Extensions::Coldstart::Runners::Coldstart' && event[:function].to_s == 'begin_imprint'
    end
    Legion::Extensions.setup
    service.rediscover_gaia
    raise 'Unexpected extensions during startup' unless Legion::Extensions.loaded_extensions.sort == enabled.sort
    raise 'Imprint did not run through Runner' unless completed.pop(timeout: 10)

    report = installation
    raise 'Missing verified firmware' unless report[:firmware_loaded] && report[:firmware_checks] == { containment: true, authority: true, privacy: true }
    raise 'Installation identity changed' unless Legion::Gaia.agent_id == agent
  end

  def install_history
    require 'legion/extensions/coldstart/local_models/bootstrap_state'
    Legion::Data::Model::Local::Coldstart::BootstrapState.on(database: Legion::Data::Local.connection)
                                                         .insert(id: 1, started_at_i: Time.now.to_i - 604_800, observation_count: PRIOR_COUNT,
                                                                 firmware_loaded: true, calibration_state: 'calibrated')
    raise 'A stored bit was treated as live firmware' if Legion::Extensions::Coldstart::Helpers::Bootstrap.instance.progress[:firmware_loaded]
  end

  def installation
    report = Legion::Extensions::Coldstart::Runners::Coldstart.coldstart_progress
    raise 'Wrong installation scope' unless report[:scope] == :installation

    report
  end

  def local_owner
    person = 'local-reader'
    @owners = { person => @server.owner(person: person) }
    raise 'Unexpected loopback principal' unless @owners[person] == 'system:local-reader'
    raise 'A personal boot invented experience' unless profile(person: person).fetch(:observations) == 0

    exercise_local_grant(person: person)
    raise 'Operator actions fabricated contact' unless installation[:observation_count].zero? && Legion::Gaia.sensory_buffer.empty?

    loopback(person: person)
  end

  def exercise_local_grant(person:)
    binding = access(person: person, request: { approved: true })
    selector = binding.slice(:agent_id, :scope)
    path = File.absolute_path('guide.md')
    File.write(path, CANARY)
    sources = Legion::Extensions::Knowledge::Helpers::ApprovedSources
    approvals = Legion::Extensions::Knowledge::Helpers::ApprovalFile.new
    row = sources.approval(**selector, path: path, approved: true)
    raise 'Unapproved document imported' unless row && sources.current(**selector).empty?

    _, attempt = @server.post(person: person, path: '/api/coldstart/ingest', body: { approved: true, path: path })
    raise 'A client designated an arbitrary source' unless attempt.code == '422' && sources.current(**selector).empty?
    raise 'Approval failed' unless approvals.grant!(owner: binding.fetch(:owner), row: row)
    raise 'Granted revision unavailable' unless sources.current(**selector).map(&:id) == [row.fetch(:document_id)]
    raise 'Approval crossed instances' unless sources.current(**selector, agent_id: 'another-agent').empty?

    revoke = access(person: person, request: { revoke: true })
    raise 'Revoke changed owner or project' unless revoke == binding

    selected = revoke.merge(path: path, purpose: :reference)
    revision = approvals.revision(**selected)
    raise 'Local approval revision mismatch' unless revision == row.fetch(:revision)
    raise 'Local revoke failed' unless approvals.revoke!(**selected, revision: revision)
    raise 'Revoked source remained active' unless sources.current(**selector).empty?
  end

  def access(person:, request:)
    identity, response = @server.post(person: person, path: '/api/coldstart/ingest', body: request)
    raise 'Approval identity changed' unless identity == @owners.fetch(person)
    raise "Approval binding failed HTTP #{response.code}" unless response.code == '200'

    Legion::JSON.load(response.body).fetch(:data)
  end

  def arrive
    raise 'Installation history was reset' unless installation.values_at(:observation_count, :calibration_state) == [PRIOR_COUNT, :calibrated]

    path = File.absolute_path('reference.md')
    note = "Irrigation calendar. #{CANARY}."
    File.write(path, note)
    approved = [PEOPLE.first, PEOPLE.last].map do |person|
      Legion::Gaia.source_approval(identity: @owners.fetch(person), path: path, approved: true, sha256: Digest::SHA256.hexdigest(note))
    end
    raise 'Could not authorize a fresh scope' unless approved.all? && approved.first[:scope] != approved.last[:scope]

    configure(sources: approved)
    raise 'A document fabricated human experience' unless PEOPLE.all? { |person| profile(person: person)[:observations].to_i.zero? }

    first = visit(person: PEOPLE.first, id: 'first', text: REQUEST, kind: 'clarification')
    question = @turn.fetch(:guidance)
    File.write('previous-response', first)
    visit(person: PEOPLE[1], id: 'first', text: REQUEST, kind: 'onboarding')
    @server.provider.omit_prompt = true
    visit(person: PEOPLE.last, id: 'first', text: REQUEST, kind: nil, omitted: question)

    assert_isolation
    { first: topic(person: PEOPLE.first), control: topic(person: PEOPLE[1]) }
  end

  def configure(sources:)
    Legion::Settings[:extensions][:knowledge][:approved_sources] = sources
    File.write('operator.json', Legion::JSON.dump({ extensions: { knowledge: { approved_sources: sources } } }))
  end

  def visit(person:, id:, text:, kind:, **options)
    omitted = options.delete(:omitted)
    answer = nil
    response_id = submit(person: person, id: id, text: text, **options) do |response|
      answer = Legion::JSON.load(response.body).fetch(:choices).first.fetch(:message).fetch(:content)
    end
    raise 'Unrecorded contact' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    expected = kind && Legion::Gaia::VisibleGrowth::PROMPTS.fetch(kind).first
    raise "Unexpected visible outcome for #{id}" unless answer == [ReviewProvider::REPLY, expected].compact.join("\n")

    records = GaiaPartnerSmoke.receipts.select { |row| row[:identity] == @owners.fetch(person) }
    if omitted
      # The same first-turn question reached the provider, but only the
      # ordinary reply reached this reader. No standing advice was applied.
      same_question = @turn[:guidance] == omitted && omitted.include?(Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION)
      raise 'Silent control did not receive the same question' unless same_question
      raise 'Silent control unexpectedly received standing advice' unless @system.empty?
      raise 'Omitted question received delivery credit' unless records.empty? && dialogue(person: person)[:question].nil?

      return response_id
    end

    records = records.select { |row| row[:response_id] == response_id }
    raise "Expected one delivery for #{id}" unless records.one? && records.first.values_at(:exchange_id, :delivery_status) == [id, 'sent']

    kinds = records.flat_map { |row| row.dig(:selected, :adjustments) }.filter_map { |item| item[:kind] }
    visible = kinds & Legion::Gaia::VisibleGrowth::PROMPTS.keys
    raise "Wrong visible receipt for #{id}" unless visible == Array(kind)

    response_id
  end

  def topic(person:)
    profile(person: person).fetch(:selected_pursuit).fetch(:topic)
  end

  def assert_isolation
    PEOPLE.each do |person|
      report = profile(person: person)
      raise 'An installation count became a human count' unless report[:observations] == 1 && report.fetch(:imprint)[:active]
      raise 'A source became an independent human fact' unless report[:concepts].size == 2 && report[:selected_pursuit][:evidence_ids].one?
    end
    raise 'An approved source crossed owners' unless PEOPLE.map { |p| topic(person: p) } == [TOPICS.first, TOPICS.last, TOPICS.first]
    raise 'A duplicate contact advanced installation progress' unless installation[:observation_count] == PRIOR_COUNT + PEOPLE.size
    raise 'Source text reached the model' if Legion::JSON.dump([@server.provider.requests, @server.provider.interpretations]).include?(CANARY)
  end

  def resume
    assert_isolation
    questions = PEOPLE.map { |person| dialogue(person: person).dig(:question, :decision) }
    raise 'A question survived without visible delivery' unless questions == ['reference', nil, nil]

    submit(person: PEOPLE.first, id: 'first', text: REQUEST)
    raise 'Repeated a delivered clarification' if [@system, @turn[:guidance]].any? { |part| part.include?(Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION) }
    raise 'A retry queued a second contact' unless Legion::Gaia.sensory_buffer.empty?

    assert_isolation

    person = PEOPLE.first
    visit(person: person, id: 'answer', text: CONFIRM, kind: nil, in_reply_to: File.read('previous-response'))
    answers = @server.provider.interpretations.filter_map { |input| input.dig(:clarification, :decision) }
    raise 'An answer was not linked to its delivered question' unless answers == ['reference']

    state = dialogue(person: person)
    raise 'The confirmed reference decision was lost' unless state[:question].nil? && state.dig(:reference_choice, :use_reference)

    visit(person: person, id: 'graduate', text: 'Please check the orchard plan.', kind: 'graduation')
    report = profile(person: person)
    raise 'Wrong graduation threshold' unless report[:observations] == 3 && report.dig(:imprint, :active) == false
    raise 'An unrelated person graduated' unless profile(person: PEOPLE[1]).dig(:imprint, :active)

    identity = @owners.fetch(person)
    before = Legion::Gaia.decide(identity: identity, task: TOPICS.first)
    raise 'Approval did not survive restart' unless before[:next_action] == :review_reference

    configure(sources: [])
    after = Legion::Gaia.decide(identity: identity, task: TOPICS.first)
    raise 'Revoked source still in use' unless after[:next_action] == :prepare_locally && after[:goal_id] == before.fetch(:goal_id)

    submit(person: person, id: 'withdraw', text: WITHDRAW)
    raise 'Withdrawal was not learned' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    held_concept(person: person)

    { accepted: report[:observations], graduated: true }
  end

  def held_concept(person:)
    held = profile(person: person).fetch(:concepts).find { |item| item[:topic] == TOPICS.first }
    raise 'No pending removal' unless held&.fetch(:forget_pending)

    status = activity(person: person)
    raise 'Missing public hold reason' unless status.dig(:work, :reason) == 'confirmation_required' && status.dig(:dream, :reason) == 'confirmation_required'

    decision = Legion::Gaia.decide(identity: @owners.fetch(person), task: TOPICS.first)
    raise 'Pending removal still influenced the decision' unless decision[:status] == :abstained

    held.fetch(:id)
  end

  def confirm_removal
    person, peer = PEOPLE
    id = held_concept(person: person)
    raise 'Removed without confirmation' unless @server.forget(person: person, concept_id: id) == '400'
    raise 'Another person could remove a concept' unless @server.forget(person: peer, concept_id: id, confirm: true) == '409'
    raise 'A failed attempt cleared the hold' unless held_concept(person: person) == id
    raise 'Confirmed removal failed' unless @server.forget(person: person, concept_id: id, confirm: true) == '200'

    before = profile(person: person).fetch(:observations)
    submit(person: person, id: 'old-answer', route: :responses, text: CONFIRM, conversation_id: nil, previous_response_id: File.read('previous-response'))
    report = profile(person: person)
    raise 'A late answer restored the old dialogue' unless report[:observations] == before && Legion::Gaia.sensory_buffer.empty?
    raise 'Wrong concept removed' unless report[:concepts].map { |item| item[:topic] } == [TOPICS.last]
    raise 'A different person lost evidence' unless profile(person: peer).fetch(:concepts).size == 2

    { remaining: TOPICS.last }
  end
end
