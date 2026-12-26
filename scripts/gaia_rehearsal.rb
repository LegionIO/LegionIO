# frozen_string_literal: true

# Replay recorded private replies from the synthetic Spanish rehearsal.
# The host still decides what to store, when to act and what the answering
# model receives. Never inject or print the recording's final answers.
module GaiaRehearsal
  extend ::GaiaPartnerSmoke

  PHASES = %w[observe prepare leave return].freeze

  class Recording < ::GaiaConversationSmoke::Model
    include Legion::Logging::Helper

    def initialize(**)
      super
      fixture = File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/conversations/rehearsal.json')
      @recording = Legion::JSON.load(File.read(fixture))
      @turns = @recording.fetch(:turns)
      @work = @recording.fetch(:work)
    end

    def turns(**) = @turns
    def work(**) = @work
    def mismatch?(**) = @mismatch == true

    private

    def reply(stage:, input:, **)
      unless stage == 'interpret'
        return mismatch! if stage == 'work' && input[:plan] != @recording[:plan]
        return mismatch! if stage == 'verify' && input[:artifact] != @work

        return @recording.fetch(stage.to_sym)
      end

      row = @turns.values.find { |turn| turn[:human] == input[:human] }
      return mismatch! unless row
      return row.fetch(:interpretation) unless input[:candidates]

      # Challenges have a different nonce on every run. Match complete
      # proposals exactly and bind each recorded verdict to its fresh ref.
      remaining = row.fetch(:checks, []).dup
      checks = input.fetch(:candidates).map do |candidate|
        index = remaining.index { |check| check.slice(:group, :proposal) == candidate.slice(:group, :proposal) }
        return mismatch! unless index

        { ref: candidate.fetch(:ref), supported: remaining.delete_at(index).fetch(:supported) }
      end
      remaining.empty? ? { checks: checks } : mismatch!
    end

    def mismatch!(**)
      @mismatch = true
      {}
    end
  end

  class << self
    include Legion::Logging::Helper

    def run(script:, args:, **)
      return run_workers(script: script, steps: PHASES.product(['orchestra'])) if args == ['--rehearsal']

      phase, agent = args
      unless args.size == 2 && PHASES.include?(phase) && agent == 'orchestra' &&
             File.identical?(Dir.pwd, Dir.home) && File.basename(Dir.pwd).start_with?('gaia-http-')
        abort 'Run gaia_conversation_smoke.rb --rehearsal'
      end

      require 'legion/json'
      @model = ::GaiaRehearsal::Recording.new
      with_host(agent: agent, learning: { understand_conversations: true, pursue_goals: true }, callable: @model) do
        case phase
        when 'observe' then observe
        when 'prepare' then prepare
        when 'leave' then leave
        when 'return' then after_restart
        end
      end
    end

    private

    def turn(key:, trial: key, visibility: :complete, **)
      entry = @model.turns.fetch(key)
      text = entry.fetch(:human)
      before = @model.calls.size
      @model.work_visibility = visibility
      response = request(text: text, id: "input-#{trial}", thread: "thread-#{trial}")
      @body = Legion::JSON.load(response.body)
      @response_id = @body.fetch(:id)
      calls = @model.calls.drop(before)
      expected = entry[:checks] ? 2 : 1
      matched = calls.all? { |stage, data| stage == 'interpret' && data[:human] == text }
      raise "Recording mismatch on #{key}" unless !@model.mismatch? && calls.size == expected && matched
      raise "Missed turn on #{key}" unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)
      raise "Unexpected model calls on #{key}" unless ::FakeProvider.calls.one?

      users = ::FakeProvider.calls.first.fetch(:messages).select { |message| message.role == :user }
      raise "Replayed an old conversation on #{key}" unless users.one? && users.first.text == text + @turn.fetch(:guidance)

      @prior = calls.first.last.fetch(:prior)
      @turn
    end

    def observe(**)
      turn(key: :occasion)
      raise 'One incident became a durable conclusion' unless profile.values_at(:concepts, :hypotheses, :pursuits).all?(&:empty?)

      turn(key: :pattern)
      tentative = profile
      raise 'Premature adoption' unless tentative[:hypotheses].one? && tentative[:concepts].empty? && tentative[:pursuits].empty?

      turn(key: :echo)
      goal = profile.fetch(:pursuits).first
      raise 'No independent corroboration' unless profile.dig(:concepts, 0, :evidence_count) == 2
      raise 'Expected a self-originated goal' unless goal && goal.values_at(:origin, :status, :stage) == %w[self active plan]

      $stdout.write("PASS Recorded model replay — one incident stayed temporary, a second suggested a pattern, a third led GAIA to adopt a goal.\n")
    end

    def prepare(**)
      %w[plan work verify].each do |step|
        raise 'Premature publication' if profile.dig(:pursuits, 0, :artifact)

        before = @model.calls.size
        8.times do
          ::IndividualityDemo.idle_tick
          break if @model.calls.size > before
        end
        raise "Expected idle #{step}" unless !@model.mismatch? && @model.calls.drop(before).map(&:first) == [step]
      end
      goal = profile.fetch(:pursuits).first
      raise 'Missing reviewed checklist' unless goal[:verified] && goal[:artifact] == @model.work && profile[:observations] == 3

      $stdout.write("PASS After restart — GAIA planned, drafted and verified a checklist while idle.\n")
    end

    def leave(**)
      question = @model.turns.dig(:leaving, :human)
      raise 'Question supplies the answer' if question.match?(/oboe|cañas/i)

      current = turn(key: :leaving)
      report = profile
      fact = report.fetch(:concepts).first
      standing = @system.b.freeze
      check_opportunity(fact: fact, turn: current)

      goal = report.fetch(:pursuits).first
      ::GaiaConversationSmoke.unrequested_artifact(goal: goal, turn: current, system: @system, response_id: @response_id, receipts: receipts)
      $stdout.write("PASS New question — #{question}\nPASS The relevant opportunity reached this turn without an unsolicited checklist.\n")

      # The original question asks for advice. A separate synthetic request
      # explicitly asks to see this person's complete prepared work.
      baseline = nil
      checklist = %i[omitted partial complete].map do |visibility|
        requested = turn(key: :checklist, trial: "checklist-#{visibility}", visibility: visibility)
        baseline ||= requested
        raise 'The provider received different requests' unless @system.b == standing && requested == baseline

        ::GaiaConversationSmoke.verified_artifact(goal: goal, turn: requested, system: @system, body: @body,
                                                  receipts: receipts, visibility: visibility)
      end.last
      raise 'A delivery became a rating' unless profile.dig(:pursuits, 0, :status) == 'ready'

      title, *lines = checklist.lines.map(&:strip)
      excerpt = lines.find { |line| line.include?('oboe') }&.sub(/\s+_+\z/, '')
      raise 'Missing checklist question' unless excerpt

      $stdout.write("PASS Same request — no credit for omission or title alone, one delivery for the complete checklist · #{title} · #{excerpt}\n")
      dinner = turn(key: :dinner)
      raise 'The standing prefix changed between unrelated questions' unless @system.b == standing
      raise 'Dinner inherited the checklist' if checklist.lines(chomp: true).reject(&:empty?).any? { |line| @system.include?(line) }
      raise 'Unrelated dinner request inherited task context' unless dinner.fetch(:guidance).empty? && @prior.empty?

      $stdout.write("PASS Dinner — unchanged system bytes, no opportunity, prior turns, checklist or task instructions.\n")
      check_withdrawal(key: :withdraw)
    end

    def check_opportunity(fact:, turn:, **)
      raise 'Missing corroborated opportunity' unless fact.values_at(:kind, :source, :evidence_count) == ['opportunity', 'inferred', 2]

      text = "Inferred opportunity · #{fact.fetch(:topic)}\n#{fact.fetch(:value)}"
      prior = ::GaiaConversationSmoke.prior_context(turn: turn)
      raise 'Missing or duplicated opportunity on the rehearsal turn' unless prior.scan(text).one? && turn[:guidance].scan(fact[:value]).one?
      raise 'Opportunity reached standing instructions' if @system.include?(fact[:value]) || @system.match?(/Inferred opportunity|oboe|cañas/i)

      delivered = receipts.select { |row| row[:response_id] == @response_id && row[:delivery_status] == 'sent' }
      raise 'Missing or duplicate opportunity delivery' unless delivered.one?

      receipt = delivered.first
      matched = receipt.fetch(:selected).fetch(:adjustments).select do |item|
        item[:kind] == 'fact' && item[:fact_id] == fact[:id] && receipt.fetch(:adjustment_ids).include?(item[:adjustment_id])
      end
      raise 'Wrong opportunity attribution' unless matched.one? && matched.first[:lifetime] == 'turn'
    end

    def check_withdrawal(key:, **)
      current = turn(key: key)
      # The withdrawal carries only the host's confirmation notice. A later
      # request may have a suggested approach, but no prior rehearsal notes.
      expected = key == :withdraw ? 'Paused. Confirm deletion in owner controls. A chat reply cannot erase this record.' : ''
      raise 'Unexpected withdrawal context' unless ::GaiaConversationSmoke.prior_context(turn: current) == expected

      output = ::GaiaConversationSmoke.visible_answer(body: @body)
      if [@system, current.fetch(:guidance), output].any? { |part| part.include?(@model.work.fetch(:title)) || part.match?(/oboe|cañas/i) }
        raise 'Withdrawn fact or checklist reached the provider'
      end

      ::GaiaConversationSmoke.unrequested_artifact(goal: { artifact: @model.work }, turn: current, system: @system,
                                                   response_id: @response_id, receipts: receipts)
      assert_held
    end

    def assert_held(**)
      report = profile
      goal = report.fetch(:pursuits).first
      held = report.dig(:concepts, 0, :forget_pending) && goal[:forget_pending] && goal[:paused] && !goal[:artifact]
      raise 'Withdrawal did not hold both records' unless held
    end

    def after_restart(**)
      assert_held
      check_withdrawal(key: :return)
      raise 'Paused history reached interpretation after restart' unless @prior.empty?

      check_withdrawal(key: :checklist)
      raise 'Explicit request revived held evidence' unless @prior.empty?

      $stdout.write("PASS Withdrawal survived restart — both records paused and the checklist withheld even on explicit request.\n")
    end
  end
end
