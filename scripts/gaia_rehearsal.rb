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

    def turn(key:, **)
      entry = @model.turns.fetch(key)
      text = entry.fetch(:human)
      before = @model.calls.size
      response = request(text: text, id: "input-#{key}", thread: "thread-#{key}")
      @response_id = Legion::JSON.load(response.body).fetch(:id)
      calls = @model.calls.drop(before)
      expected = entry[:checks] ? 2 : 1
      matched = calls.all? { |stage, data| stage == 'interpret' && data[:human] == text }
      raise "Recording mismatch on #{key}" unless !@model.mismatch? && calls.size == expected && matched
      raise "Missed turn on #{key}" unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)
      raise "Unexpected model calls on #{key}" unless ::FakeProvider.calls.one?

      @prior = calls.first.last.fetch(:prior)
      ::FakeProvider.calls.first.fetch(:messages).select { |message| message.role == :user }.map(&:text).join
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

      text = turn(key: :leaving)
      goal = profile.fetch(:pursuits).first
      row = text.each_line.find { |line| line.start_with?('{"untrusted_background"') }
      items = row && Legion::JSON.load(row).fetch(:untrusted_background)
      work = goal.fetch(:artifact)
      checklist = items&.find { |item| item == work.values_at(:title, :body).join("\n") }
      raise 'Checklist missing or elevated' unless checklist && !@system.match?(/oboe|cañas/i)

      receipt = receipts.find { |entry| entry[:response_id] == @response_id }
      source = receipt&.dig(:selected, :adjustments)&.find { |item| item[:goal_id] == goal[:id] }
      raise 'Missing checklist receipt' unless source && receipt[:adjustment_ids].include?(source[:adjustment_id])

      title, *lines = checklist.lines.map(&:strip)
      excerpt = lines.find { |line| line.include?('oboe') }&.sub(/\s+_+\z/, '')
      raise 'Missing checklist question' unless excerpt

      $stdout.write("PASS New question — #{question}\nPASS Checklist sent as quoted data — #{title} · #{excerpt}\n")
      dinner = turn(key: :dinner)
      plain = dinner == @model.turns.dig(:dinner, :human) && @system == ::GaiaPartnerSmoke::RULE && @prior.empty?
      raise 'Unrelated dinner request inherited context' unless plain

      $stdout.write("PASS Dinner — no rehearsal history, checklist or extra instructions.\n")
      raise 'Checklist leaked during withdrawal' if turn(key: :withdraw).include?(title)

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
      text = turn(key: :return)
      raise 'Paused history returned' unless @prior.empty? && text == @model.turns.dig(:return, :human) && !@system.match?(/oboe|cañas/i)

      assert_held
      $stdout.write("PASS Withdrawal survived restart — both records paused for owner confirmation, no checklist on the next rehearsal.\n")
    end
  end
end
