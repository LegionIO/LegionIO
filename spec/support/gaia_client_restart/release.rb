# frozen_string_literal: true

# Exercise the two distinct permissions from a real conversation. Only the
# executive worker may score the fixtures. A narrative is never a verdict.
class ReleaseReview < ColdstartReview
  include Legion::Logging::Helper

  PHASES = %w[schema intent measure apply withdrawn observed].freeze
  TASK = 'release_review'
  IDLE_TIMING = { active_timeout: 0.000001, sentinel_to_dream_threshold: 0.000001, dream_idle_threshold: 0.000001 }.freeze
  FOCI = %w[rollback upgrade rollback].freeze
  INTENTS = { 'For releases, always check rollback first.' => 'rollback', 'For releases, always check upgrade first.' => 'upgrade' }.freeze
  METHODS = %w[fixture_replay contract_diff].freeze

  def run(phase:, order:, **)
    return ReviewServer.new.schema if phase == 'schema'

    @shared = true
    @stale_sample = order == 'stale_sample'
    @expected = @stale_sample ? METHODS.last : METHODS.first
    super
  end

  class Provider < ColdstartReview::Provider
    include Legion::Logging::Helper

    attr_accessor :on_narration, :echo_checks

    private

    def answer(messages:, turn:, **)
      on_narration&.call if messages.last.text.include?('"current"')
      return super unless echo_checks && turn[:input] == ClientRestart::QUESTION

      # Echo only the public check and method phrases already present in the
      # provider request. No owner, history, fixture or verdict is available.
      phrases = Legion::Gaia::Mind::Preparation::STEPS.values + Legion::Gaia::Mind::Preparation::METHODS.values
      allowed = Regexp.union(phrases)
      directives = turn[:guidance].lines.grep(/\APrioritize /)
      projected = directives.flat_map { |line| line.scan(allowed) }
      [super, *projected].join("\n")
    end

    def interpretation(messages:)
      input = Legion::JSON.load(messages.last.text)
      @interpretations << input
      human = input.fetch(:human)
      focus = INTENTS[human]
      preference = { kind: 'preference', domain: TASK, scope: 'standing', focus: focus }
      if input[:candidates]
        checks = input[:candidates].map do |candidate|
          supported = focus && candidate[:group] == 'signals' && candidate[:proposal] == preference && candidate[:evidence] == human
          { ref: candidate.fetch(:ref), supported: supported }
        end
        return Legion::JSON.dump({ checks: checks })
      end

      result = {
        domain: TASK, topic: 'release', cues: ['release'], relevant_ids: [], preferences: [], signals: [], concepts: [],
        direction: { check: '', countercheck: '', evidence: '', ref: '' }
      }
      result[:signals] << preference.merge(alternative: '', evidence: human) if focus
      Legion::JSON.dump(result)
    end
  end

  private

  def startup(agent:, **)
    require 'legion/extensions/agentic/language/narrator'
    require 'legion/extensions/agentic/self/reflection'
    super
  end

  def exercise(phase:)
    case phase
    when 'intent' then establish
    when 'measure' then measure
    when 'apply' then apply
    when 'withdrawn' then withdrawn
    when 'observed' then observed
    end
  end

  def grant_cases
    Dir.mkdir('.cases', 0o700)
    guide = File.absolute_path('.cases/review.md')
    File.write(guide, "Local release_review reference. Check rollback with the previous reader and upgrade with the new one. #{CANARY}.")
    permissions = PEOPLE.each_with_index.flat_map do |person, index|
      owner = @owners.fetch(person)
      reference = Legion::Gaia.source_approval(identity: owner, path: guide, approved: true)
      next [reference] if index == 2

      path = File.absolute_path(".cases/case-#{index}.json")
      File.write(path, Legion::JSON.dump(document(focus: FOCI.fetch(index))))
      [reference, Legion::Gaia.source_approval(identity: owner, path: path, purpose: :release_check, approved: true)]
    end
    raise 'Missing operator grant' unless permissions.size == 5 && permissions.all?

    configure(sources: permissions)
  end

  def establish
    grant_cases
    PEOPLE.zip(FOCI).each do |person, focus|
      raise 'An instance borrowed a shared identity' if profile(person: person)[:available]

      submit(person: person, id: 'intent', text: INTENTS.key(focus))
      raise 'Input contained a preselected method' if method_markers.any? { |marker| @system.include?(marker) || @turn[:guidance].include?(marker) }
      raise 'Did not observe the release request' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)
      raise 'Lost the release goal' unless profile(person: person).fetch(:selected_goal).values_at(:domain, :focus) == [TASK, focus]
      raise 'A document alone determined a method' unless decision(person: person)[:method_evidence_ids].empty?
    end
    extractions, reviews = @server.provider.interpretations.partition { |row| row[:candidates].nil? }
    raise 'Unexpected extractions or reviews' unless [extractions, reviews].all? { |rows| rows.map { |row| INTENTS[row[:human]] } == FOCI }

    { requests: PEOPLE.size }
  end

  # Both readers observe identical records. Only which artifact predicts
  # field presence correctly differs. The third person authorizes prose only.
  def document(focus:)
    cases = [
      { required: ['queue'], fixture: { queue: 'jobs' }, contract: ['q'], observed: { queue: 'jobs' } },
      { required: ['retry'], fixture: { attempts: 1 }, contract: ['retry'], observed: { attempts: 2 } }
    ]
    if @stale_sample
      cases[0].merge!(fixture: { q: 'jobs' }, contract: ['queue'])
      cases[1].merge!(fixture: { retry: 1 }, contract: ['attempts'])
    end
    { task: TASK, focus: focus, trials: cases }
  end

  def decision(person:)
    Legion::Gaia.decide(identity: @owners.fetch(person), task: TASK)
  end

  def method_markers
    Legion::Gaia::Mind::Preparation::METHODS.values_at(*METHODS)
  end

  def measure
    verify_restored_schedule

    # Shorten idle thresholds only. The persisted clocks, scheduler, journal,
    # task dispatch and worker must make all transitions on their own.
    checks = idle_work(rounds: 5)
    raise 'Unexpected number of verified Executive checks' unless checks == METHODS.size

    verify_methods
    inspect_activity
    { journals: verify_journals, checks: checks }
  end

  def verify_restored_schedule
    raise 'A new VM replayed human input' unless Legion::Gaia.sensory_buffer.empty?
    raise 'Prior observations lost' unless PEOPLE.all? { |person| profile(person: person)[:observations] == 1 }

    PEOPLE.each do |person|
      status = activity(person: person)
      raise 'Pending work invisible to its owner' unless status[:work].values_at(:status, :reason, :active_goals) == ['eligible', 'preparation', 1]

      dream = status.fetch(:dream)
      raise 'Missing idle threshold' unless dream.values_at(:status, :reason, :reviews) == ['waiting', 'idle_threshold', 0]
      raise 'Unexpected attempt before the first dream' unless dream[:last_attempt_at].nil? && Time.iso8601(dream.fetch(:next_due_at)) > Time.now
    end
  end

  def verify_journals
    journals = @server.provider.requests.filter_map do |request|
      text = request.fetch(:messages).last.last
      Legion::JSON.load(text) if text.include?('"current"')
    end
    targets = journals.map do |journal|
      FOCI.uniq.find do |focus|
        check = Legion::Gaia::Mind::Preparation::STEPS.fetch(focus)
        journal.dig(:current, :questions).one? { |text| text.include?('approved') && text.include?(focus) } &&
          journal.dig(:current, :next_checks).include?(check)
      end
    end
    raise 'A review lost its approved question or its check' unless targets.tally == FOCI.tally
    raise 'Source leaked into the dream' if Legion::JSON.dump(@server.provider.requests).include?(CANARY)
    raise 'Dream became human history' unless PEOPLE.all? { |person| profile(person: person)[:observations] == 1 }

    histories = PEOPLE.map { |person| dialogue(person: person).fetch(:dream_reviews) }
    raise 'An idle scope was missed or duplicated' unless histories.all?(&:one?)
    raise 'A prose-only approval scheduled a measurement' unless histories.map { |items| items.first[:disposition] } == %w[proposed proposed reviewed]

    histories.each do |entries|
      review = entries.first
      raise 'Missing cited checks' unless review[:source] == 'llm' && review[:fingerprints].values_at(:questions, :next_checks).all?
    end
    journals.size
  end

  def inspect_activity
    PEOPLE.zip(%w[proposed proposed reviewed]).each do |person, outcome|
      status = activity(person: person)
      dream = status.fetch(:dream)
      work = status.fetch(:work)
      raise 'Missing owner review' unless dream.values_at(:reviews, :last_outcome) == [1, outcome]
      raise 'The owner cannot inspect citations' unless dream[:evidence_counts].values_at(:questions, :next_checks) == [1, 1]
      raise 'Missing sleep reason' unless dream[:status] == 'waiting' && %w[backoff unchanged_evidence].include?(dream[:reason])
      raise 'Missing next review boundary' unless Time.iso8601(dream.fetch(:next_due_at)) > Time.iso8601(dream.fetch(:last_attempt_at))
      raise 'Completed work still pending' unless work.values_at(:reason, :pending_measurements) == ['no_work', 0] && work[:last_attempt_at]
    end
  end

  def idle_work(rounds:, expected_reviews: PEOPLE.size)
    Legion::Settings[:extensions][:tick].merge!(IDLE_TIMING)
    queue = Legion::Transport::Connection.channel.queue_declare_without_recording_topology('release-check-observer')
    queue.bind('task', routing_key: Legion::Transport::Task::Protocol::ROUTES.fetch(:check_subtask))
    results = Queue.new
    finished = Queue.new
    Legion::Events.on('task.completed') do |event|
      case event.values_at(:runner_class, :function)
      when ['Legion::Extensions::Agentic::Executive::Runners::Goals', 'advance'] then finished << :executive
      when ['Legion::Extensions::Agentic::Language::Runners::Dream', 'review'] then finished << :dream
      end
    end
    consumer = queue.subscribe(manual_ack: false) do |_delivery, _properties, payload|
      task = Legion::JSON.load(payload)
      next unless task[:runner_class] == Legion::Extensions::Agentic::Executive::Runners::Goals.name && task[:function] == 'advance'

      results << task
    end
    reviews = 0
    checks = (PEOPLE.size * rounds).times.count do
      tick = Legion::Extensions::Tick::Runners::Tick.heartbeat
      raise 'Idle heartbeat failed' unless tick[:success]
      next false unless tick[:status] == :queued

      raise 'Executive did not drain' unless Legion::Dispatch.reset!(timeout: 10)

      lane = finished.pop(timeout: 10)
      raise 'No completion after dispatch' unless lane

      if lane == :dream
        reviews += 1
        next false
      end

      task = results.pop(timeout: 10)
      raise 'No task result' unless task

      args = task.fetch(:original_args)
      raise 'Unexpected public job fields' unless args.keys.sort == %i[operation_id prepare_only started_at tick]
      raise 'Operation ID must be opaque' unless args[:operation_id].match?(/\A[a-f0-9]{64}\z/)

      result = task.fetch(:result)
      raise 'Executive did not complete' unless result && result[:success]

      File.write('previous-operation', Legion::JSON.dump(args)) if result[:status] == 'checked'
      result[:status] == 'checked' && result[:check] == { status: 'checked' }
    end
    raise 'Missing or duplicate Language jobs' unless reviews == expected_reviews

    checks
  ensure
    consumer&.cancel
  end

  def verify_methods(people: PEOPLE)
    people.zip(FOCI, [@expected, @expected, nil]).map do |person, focus, method|
      choice = decision(person: person)
      raise 'Evidence crossed an owner or method' unless choice[:method] == method && choice[:focus] == focus

      ids = choice.fetch(:method_evidence_ids)
      raise 'Duplicate or missing comparisons' unless ids.uniq == ids && ids.size == (method ? 4 : 0)

      scores = choice.fetch(:scores).transform_values { |score| score.values_at(:attempts, :successes) }
      expected = if method
                   METHODS.to_h { |name| [name, [2, method == name ? 2 : 0]] }
                 else
                   {}
                 end
      raise 'Compared unlike samples' unless scores == expected

      choice[:method]
    end
  end

  # These goals came from repeated failures and observed choices, without
  # the explicit instructions in the separate operator-approval scenario.
  def observed
    people = ClientRestart::PEOPLE
    raise 'Unexpected human input on restart' unless Legion::Gaia.sensory_buffer.empty?
    raise 'The observed histories did not reload' unless teaching_receipts.size == 10

    grant_cases
    people.each do |person|
      raise 'A grant selected a method' unless decision(person: person).fetch(:method_evidence_ids).empty?
    end
    checks = idle_work(rounds: 5, expected_reviews: people.size)
    raise 'Expected one comparison per observed goal' unless checks == people.size

    methods = verify_methods(people: people)
    people.zip(FOCI, methods).each { |person, focus, method| inspect_goal(person: person, focus: focus, method: method) }
    @server.provider.echo_checks = true
    choices = people.zip(FOCI, methods).map do |person, focus, method|
      answers = ROUTES.keys.product([false, true]).map do |route, stream|
        # A new conversation prevents a prior assistant echo from supplying
        # either phrase. Only the stored relationship can guide the reply.
        probe(person: person, focus: focus, method: method, route: route, stream: stream, conversation_id: "fresh-#{route}-#{stream}")
        visible_choice
      end
      raise 'Client replies disagreed with the measured decision' unless answers.uniq == [[focus, method]]

      answers.first
    end
    submit(person: PEOPLE.last, id: 'unfamiliar')
    raise 'An unfamiliar reviewer inherited a check' unless visible_choice == [nil, nil]
    raise 'Unfamiliar client was not recorded' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    approvals = Legion::Settings[:extensions][:knowledge][:approved_sources]
    configure(sources: approvals.reject { |row| row[:purpose] == 'release_check' })
    people.zip(FOCI).each do |person, focus|
      assert_withdrawal(person: person)
      raise 'Revocation did not preserve the human choice' unless visible_choice == [focus, nil]
    end

    { checks: checks, choices: choices }
  end

  def inspect_goal(person:, focus:, method:)
    identity = @server.owner(person: person) do |report|
      goal = report.fetch(:selected_goal)
      raise 'Idle review changed the human history' unless report[:observations] == 6
      raise 'Lost the inferred goal' unless goal.values_at(:kind, :origin, :explicit, :focus) == ['prevention', 'self', false, focus]
      raise 'Missing independent observations' unless goal.fetch(:evidence_count) >= 2

      choice = report.fetch(:decision)
      raise 'The owner cannot inspect the choice' unless choice.values_at(:focus, :method, :reason) == [focus, method, 'prevention']
      raise 'Missing reasons for focus and method' unless choice.fetch(:reasons).count { |reason| !reason.to_s.strip.empty? } == 2
      raise 'The owner cannot inspect the review' unless report.dig(:activity, :dream, :last_outcome) == 'proposed'

      prepared = report.fetch(:preparations)
      expected = [goal.fetch(:id), focus, method]
      raise 'Preparation disconnected from the goal' unless prepared.one? && prepared.first.values_at(:goal_id, :focus, :method) == expected
    end
    raise 'Wrong owner of the inspected decision' unless identity == @owners.fetch(person)
  end

  def visible_choice
    lines = @answer.lines(chomp: true)
    [Legion::Gaia::Mind::Preparation::STEPS, Legion::Gaia::Mind::Preparation::METHODS].map do |phrases|
      labels = lines.filter_map { |line| phrases.key(line) }
      raise 'Ambiguous or repeated guidance on the wire' if labels.size > 1

      labels.first
    end
  end

  def probe(person:, focus:, method:, **request)
    id = "probe-#{request.fetch(:route)}-#{request.fetch(:stream)}"
    delivered(person: person, id: id, **request) do |receipt|
      priorities = receipt.fetch(:selected).fetch(:adjustments).select { |item| item[:field] == 'partner_priority' }
      raise 'Check missing from the delivery receipt' unless priorities.one? && priorities.first.values_at(:task, :focus) == [TASK, focus]
    end
    actual = @server.provider.requests.last.fetch(:messages).last
    raise 'The external question changed' unless @turn[:input] == QUESTION && actual == [:user, QUESTION + @turn[:guidance]]

    choices = FOCI.uniq.select { |name| @turn[:guidance].include?(Legion::Gaia::Mind::Preparation::STEPS.fetch(name)) }
    raise 'The provider missed the owner focus' unless choices == [focus]

    selected = METHODS.zip(method_markers).filter_map { |name, marker| name if @turn[:guidance].include?(marker) }
    raise 'The provider missed the measured method' unless selected == Array(method)
  end

  def apply
    raise 'Repeated a completed dream after restart' unless idle_work(rounds: 1, expected_reviews: 0).zero? && @server.provider.requests.empty?

    inspect_activity
    replay_prior_operation
    methods = verify_methods
    PEOPLE.zip(FOCI, methods).each do |person, focus, method|
      ROUTES.keys.product([false, true]).each do |route, stream|
        probe(person: person, focus: focus, method: method, route: route, stream: stream)
      end
    end
    File.write('.cases/replacement', File.read('.cases/case-0.json'))
    File.rename('.cases/replacement', '.cases/case-0.json')
    assert_withdrawal(person: PEOPLE.first)
    raise 'Replacement invalidated another person' unless decision(person: PEOPLE[1])[:method] == @expected

    # Retain the first owner's stale row. Remove only the other owner's
    # permission to measure. All three prose permissions remain valid.
    scope = Legion::Gaia.bootstrap_scope(identity: @owners.fetch(PEOPLE[1]))
    rows = Legion::Settings[:extensions][:knowledge][:approved_sources]
    configure(sources: rows.reject { |row| row[:scope] == scope && row[:purpose] == 'release_check' })
    assert_withdrawal(person: PEOPLE[1])

    { methods: methods }
  end

  def replay_prior_operation
    args = Legion::JSON.load(File.read('previous-operation'))
    results = Queue.new
    accepted = Legion::Dispatch.submit do
      results << Legion::Ingress.run(runner_class: Legion::Extensions::Agentic::Executive::Runners::Goals,
                                     function: 'advance', source: 'lex-tick', payload: { args: args })
    end
    raise 'Redelivery did not reach the runner' unless accepted && Legion::Dispatch.reset!(timeout: 10)

    outcome = results.pop(timeout: 10)
    raise 'Accepted a redelivered job from another boot' unless outcome&.dig(:result, :status) == :stale
  end

  def withdrawn
    rows = Legion::Settings[:extensions][:knowledge][:approved_sources]
    raise 'Lost operator grant metadata' unless rows.one? { |row| row[:purpose] == 'release_check' }

    PEOPLE.each do |person|
      scope = Legion::Gaia.bootstrap_scope(identity: @owners.fetch(person))
      sources = Legion::Extensions::Knowledge::Helpers::ApprovedSources
      selector = { agent_id: Legion::Gaia.agent_id, scope: scope }
      raise 'Revoking a check withdrew prose' unless sources.current(**selector).one?
      raise 'Approval resurrected after restart' unless sources.current(**selector, purpose: :release_check).empty?

      assert_withdrawal(person: person, id: 'after-restart')
    end
    check_foreground_during_narration
    { eligible: 0 }
  end

  def assert_withdrawal(person:, id: 'revoked')
    raise 'Evidence survived withdrawal' unless decision(person: person).fetch(:method_evidence_ids).empty?

    submit(person: person, id: id)
    raise 'Withdrawn check guidance survived' if method_markers.any? { |marker| @system.include?(marker) || @turn[:guidance].include?(marker) }
    raise 'New turn did not finish' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)
  end

  # Test overlap only after the completely silent restart experiment. Hold
  # the provider on a real Language job, then finish a different person's
  # request and heartbeat before allowing the original journal to commit.
  def check_foreground_during_narration
    author = 'background-owner'
    guest = 'foreground-owner'
    [author, guest].each { |person| @owners[person] = @server.owner(person: person) }
    submit(person: author, id: 'background', text: INTENTS.key('rollback'))
    raise 'Lost the background turn' unless Legion::Gaia.heartbeat[:identity] == @owners.fetch(author)

    events = Queue.new
    release = Queue.new
    Legion::Events.on('task.completed') { |event| events << :finished if event[:function] == 'advance' }
    @server.provider.on_narration = lambda do
      events << :narrating
      raise 'Ordinary work stalled during narration' unless release.pop(timeout: 10)
    end
    begin
      wait_for_narration(events: events)
      submit(person: guest, id: 'foreground')
      raise 'A stranger borrowed private guidance' if [@system, @turn[:guidance]].any? { |part| part.match?(/rollback|upgrade|irrigation|harvest/i) }
      raise 'A concurrent turn was not learned' unless profile(person: guest).fetch(:observations) == 1
      raise 'The foreground heartbeat was blocked' unless Legion::Gaia.heartbeat[:identity] == @owners.fetch(guest)
      raise 'The held journal committed early' if dialogue(person: author)[:dream_reviews]&.any?
    ensure
      @server.provider.on_narration = nil
      release << true
      Legion::Dispatch.reset!(timeout: 10)
    end
    raise 'The interrupted journal did not commit once' unless dialogue(person: author).fetch(:dream_reviews).one?
  end

  def wait_for_narration(events:)
    Legion::Settings[:extensions][:tick].merge!(IDLE_TIMING)
    (PEOPLE.size * 5).times do
      tick = Legion::Extensions::Tick::Runners::Tick.heartbeat
      raise 'Foreground test heartbeat failed' unless tick[:success]
      next unless tick[:status] == :queued

      event = events.pop(timeout: 10)
      return if event == :narrating

      raise 'No completed work before narration' unless event == :finished && Legion::Dispatch.reset!(timeout: 10)
    end
    raise 'Language never reached its provider'
  end
end
