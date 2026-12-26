#!/usr/bin/env ruby
# frozen_string_literal: true

# Run bundle exec ruby scripts/gaia_research_smoke.rb from a development bundle.
# Each installation imports two synthetic Markdown files into isolated SQLite.
# Restart before asking about the runbook and again after verifying the draft.
# Only the owner's runbook varies. A signed user on a shared listener must
# receive no grant to consult the machine's private documents.
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_workflow_smoke')

module GaiaResearchSmoke
  PACKAGES = (GaiaWorkflowSmoke::PACKAGES + %w[lex-knowledge lex-apollo lex-llm-plexus]).freeze
  PHASES = %w[schema control import decide verify forgotten].freeze
  TOOLS = %w[legion-knowledge-query-retrieve legion-apollo-knowledge-query_knowledge legion-llm_plexus-deathmatch-request].freeze
  ACTIONS = { 'immediate' => 'begin rollback on a failed health check', 'confirm' => 'wait for a repeat check before rollback',
              'ambiguous' => 'compare the timeout with independent delivery logs before rollback' }.freeze
  EXCEPTION = 'unless the probe is unreliable'
  COUNTEREXAMPLE = 'A stale probe can time out after successful delivery.'
  PLAN_QUERY = 'What evidence should determine the initial response plan?'
  FOLLOW_UP = 'Does the runbook make an exception for an unreliable probe?'
  HISTORIES = [*ACTIONS.keys, 'approved', 'signed'].freeze

  # Publish two actual SSoT lanes. Only the provider I/O is scripted.
  # The model receives the same request each time and has no database access.
  class Model < GaiaWorkflowSmoke::Model
    include Legion::Logging::Helper

    DIMENSIONS = 1024

    attr_writer :on_plan

    def publish!(**)
      super
      key = Legion::Extensions::Llm::Inventory::Identity::InstanceKey.new(provider_family: :fixture, instance_id: 'peer')
      probe = Legion::Extensions::Llm::Inventory::ProbeCoordinator.new(instance_key: key, enqueue: ->(**) { true })
      publisher = Legion::Extensions::Llm::Inventory::Publisher.new(provider_family: :fixture)
      token = publisher.claim_instance(instance_id: 'peer', callable: self, probe_request_handle: probe)
      ready = publisher.readiness_probe_started(instance_id: 'peer', publisher_token: token)
      draft = offer.to_h
      embedding = Legion::Extensions::Llm::Inventory::OperationEvidence.new(operation: :embed, status: :supported, source: :provider_implementation)
      capability = Legion::Extensions::Llm::Inventory::CapabilityEvidence.new(capability: :embedding, status: :supported, source: :provider_catalog)
      dimensions = Legion::Extensions::Llm::Inventory::ValueEvidence.new(value: [DIMENSIONS], status: :known, source: :provider_catalog)
      peer = Legion::Extensions::Llm::Inventory::OfferingDraft.new(
        **draft,
        model:                         'review-peer',
        provider_native_key:           'review-peer',
        operation_evidence:            draft[:operation_evidence].merge(embed: embedding),
        capability_evidence:           draft[:capability_evidence].merge(embedding: capability),
        embedding_dimensions_evidence: dimensions
      )
      publisher.activate_instance_snapshot(instance_id: 'peer', publisher_token: token, offerings: [peer], sequence: 0, probe_token: ready)
    end

    def embed(model:, text:, **)
      # Both documents tie on similarity. Only access scope can exclude the other row.
      vector = [1.0] + Array.new(DIMENSIONS - 1, 0.0)
      { text: text, model: model, embedding: text.is_a?(Array) ? text.map { vector.dup } : vector }
    end

    private

    def interpretation(messages:, **)
      input = Legion::JSON.load(messages.last.text)
      @on_plan&.call if input[:stage] == 'plan'
      return investigate(messages: messages, input: input, question: PLAN_QUERY, purpose: 'approved_reference') if input[:phase] == 'plan'

      if input[:stage] == 'verify' || input[:phase] == 'verify'
        raise 'Verifier inherited a reviewer answer' if messages.any? { |message| message.text.include?(COUNTEREXAMPLE) }
        return investigate(messages: messages, input: input, question: FOLLOW_UP, purpose: 'independent_check') if input[:stage] == 'research'
      end
      return super unless input[:stage] == 'research'

      @interpretations << input
      tool, question = case input.dig(:observation, :tool)
                       when nil then [TOOLS.first, 'What does the private runbook recommend?']
                       when TOOLS.first then [TOOLS[1], "Find this runbook passage: #{passage(input: input)}"]
                       when TOOLS[1] then [TOOLS.last, "Review this policy. #{passage(input: input)} Does a timeout justify immediate rollback?"]
                       else ['done', '']
                       end
      Legion::JSON.dump({ action: tool, question: question })
    end

    def investigate(messages:, input:, question:, purpose:)
      @interpretations << input
      if input[:phase] == 'verify'
        raise 'Reviewer checked its own opinion' if input.fetch(:available).include?(TOOLS.last)
        raise 'Verification inherited a work question' if Array(input[:prior]).any? { |prior| prior.key?(:question) || prior.key?(:summary) }
      end
      if input[:observation]
        raise 'Research continuation lost the question' unless messages.any? { |message| message.text.include?(question) }
        raise 'No exception found' unless passage(input: input).include?(EXCEPTION)

        return Legion::JSON.dump({ action: 'done', question: '' })
      end

      raise 'Unexpected independent lookup' unless input[:purpose] == purpose && input[:available].include?(TOOLS.first)

      Legion::JSON.dump({ action: TOOLS.first, question: question })
    end

    def answer(messages:, **)
      text = messages.map(&:text).join(' ')
      return super unless text.include?('Review this policy.')

      immediate = text.include?(ACTIONS.fetch('immediate'))
      raise 'Reviewer lost the source' unless immediate || text.include?(ACTIONS.fetch('confirm'))

      if messages.last.text.start_with?('Decision:')
        return "Decision: no\nEvidence: #{COUNTEREXAMPLE}\n[[DONE]]" if text.include?(EXCEPTION)

        evidence = immediate ? 'A delay extends the outage when the check is accurate.' : 'One transient timeout can clear on retry.'
      else
        evidence = immediate ? 'The timeout meets the failure trigger.' : 'A single timeout falls short of two failures.'
      end
      "Decision: #{immediate ? 'yes' : 'no'}\nEvidence: #{evidence}\n[[DONE]]"
    end

    def passage(input:)
      rows = input.fetch(:observation).fetch(:sources)
      raise 'Expected one owner source' unless rows.one? && !rows.first.fetch(:content).include?('unrelated source')

      rows.first.fetch(:content)
    end

    def summary(input:, **)
      return GaiaWorkflowSmoke::BASELINE unless input[:observation]

      # The two immediate-action sources share the first opinion. The
      # conflicting review alone supplies the stale-probe counterexample.
      first, second = input.fetch(:observation).fetch(:sources)
      decision = first.fetch(:content).start_with?('Decision: yes') ? 'immediate' : 'confirm'
      decision = 'ambiguous' if second.fetch(:content).include?(COUNTEREXAMPLE)
      "Establish a Synapse report baseline and #{ACTIONS.fetch(decision)}."
    end
  end

  class Trial < GaiaWorkflowSmoke::Review
    include Legion::Logging::Helper

    def execute(phase:, history:, **)
      @shared = File.absolute_path('research.sqlite3')
      raise 'Wrong fixture directory' unless File.identical?(Dir.home, Dir.pwd) && File.basename(Dir.pwd).start_with?('gaia-http-')
      raise 'Unexpected database state' unless File.exist?(@shared) == (phase != 'schema')

      isolate!
      return if phase == 'schema' && Legion::Settings[:data][:migrations][:ran]
      raise 'Migration failed' if phase == 'schema'

      @control = phase == 'control'
      @planning = history == 'approved'
      history = 'ambiguous' if @planning
      start(provider: GaiaResearchSmoke::Model.new, signed: !@control && history == 'signed', packages: PACKAGES)
      return import_runbook(text: 'An unrelated source about the same incident.') if @control

      @human = Legion::API::Token.issue_human_token(msid: 'fixture-1', name: 'Fixture', tenant_id: 'test-tenant') if @signed
      if phase == 'import'
        action = history == 'ambiguous' ? "#{ACTIONS.fetch('immediate')} #{EXCEPTION}" : ACTIONS.fetch(history, ACTIONS.values.first)
        return import_runbook(text: "The runbook says to #{action}.")
      end

      return confirm_withdrawal(history: @planning ? 'approved' : history) if phase == 'forgotten'

      decide(history: history) if phase == 'decide'
      verify(history: history, restarted: phase == 'verify')
    ensure
      stop if @started
      Legion::Data::Connection.shutdown if @connected
    end

    private

    def configure_owner
      super
      api = Legion::Settings[:api]
      api[:auth][:enabled] = @signed
      name = @control ? 'unrelated' : 'fixture'
      @principal_id = @control ? 72 : 41
      identity = { id: name, canonical_name: name, kind: :human, source: :local, db_principal_id: @principal_id, db_identity_id: 100 + @principal_id }
      Legion::Identity::Process.bind!(nil, identity)
      @owner = Legion::Identity::Middleware.system_principal(bind: api[:bind]).to_caller_hash.fetch(:requested_by).fetch(:principal_id)
      Legion::Settings[:rbac][:static_assignments] << { principal_id: 'legion:plexus', principal_type: 'service', role: 'model' }
      if @signed
        %w[fixture-1 fixture-2].each do |id|
          Legion::Settings[:rbac][:static_assignments] << { principal_id: id, principal_type: 'human', role: 'model' }
        end
      end
      Legion::Settings[:extensions][:tick].merge!(heartbeat_interval: 0.4, jitter_enabled: false)
    end

    def profile
      return super unless @signed

      result = @rack.get('/api/gaia/mind', headers(token: @human))
      raise 'Signed profile unavailable' unless result.status == 200

      Legion::JSON.load(result.body).fetch(:data)
    end

    def check_idle
      report = Legion::Gaia.mind_report(identity: @owner)
      raise 'Import created human evidence or work' unless report.fetch(:observations, 0).zero? && Array(report[:pursuits]).empty?
      raise 'Import triggered chat' unless @provider.requests.empty? && @provider.interpretations.empty?
      return unless @signed

      response = @rack.get('/api/gaia/mind', headers(token: @human))
      raise 'Signed user already known' unless response.status == 409 && Legion::JSON.load(response.body).dig(:data, :reason) == 'unfamiliar'
    end

    def runbook(owner:)
      entries = Legion::Data::Model::Apollo::Entry.where(identity_principal_id: owner, source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
      raise 'Expected one private runbook' unless entries.count == 1

      entry = entries.first
      raise 'Wrong runbook owner' unless entry.access_scope == 'private' && entry.identity_id == 100 + owner
      raise 'Wrong embedding dimensions' unless entry.embedding_dimensions == GaiaResearchSmoke::Model::DIMENSIONS

      entry
    end

    def import_runbook(text:)
      check_idle
      path = File.absolute_path(@control ? 'control.md' : 'runbook.md')
      File.write(path, text)
      job = Legion::Runner.run(runner_class: Legion::Extensions::Knowledge::Runners::Ingest, function: 'ingest_file', args: { file_path: path })
      raise 'Import task failed' unless job[:status] == 'task.completed' && Legion::Data::Model::Task[job.fetch(:task_id)]&.status == 'task.completed'

      raise 'Expected one successful chunk' unless job.fetch(:result).values_at(:success, :chunks_created, :chunks_failed) == [true, 1, 0]
      raise 'Wrong imported content' unless runbook(owner: @principal_id).content.include?(text)

      check_idle
    end

    def decide(history:)
      check_idle
      runbook(owner: @principal_id)
      # Observe the real lease while the provider has the planning request.
      # No draft, pending tool result or other assignment may appear yet.
      @provider.on_plan = method(:check_pending_plan)
      if @planning
        text = 'Synapse report. Compare the report workflow against its published runbook.'
        grant = Legion::Gaia.approve_reference(identity: @owner, content: text, approved: true, sha256: Digest::SHA256.hexdigest(text))
        raise 'Reference was not approved' unless grant[:approved]
      end
      data = Legion::JSON.dump({ model: ReviewProvider::MODEL, input: GaiaWorkflowSmoke::ASK, stream: false })
      options = headers(token: @human).merge('CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => SecureRandom.uuid, input: data)
      response = @rack.post('/v1/responses', options)
      raise "Request failed with #{response.status}" unless response.status == 200

      eventually(description: 'Verified research draft') { profile.dig(:pursuits, 0, :verified) }
      raise 'Pending review was never read' unless @inspected

      check_inference(history: history)
    end

    def check_pending_plan
      id = profile.fetch(:pursuits).first.fetch(:id)
      pending = review(path: "/api/gaia/goals/#{id}/review")
      raise 'Unexpected work at reservation' unless pending[:steps].map { |step| step[:status] } == %w[current pending pending]
      raise 'Released a pending lookup' unless pending[:research_status] == 'none' && pending[:steps].all? { |step| step[:turns].empty? }

      @inspected = true
    end

    def check_inference(history:)
      stages = @provider.interpretations.map { |row| row[:stage] }
      preliminary = @planning ? %w[research research] : []
      follow_up = history == 'ambiguous' ? %w[research research] : []
      expected = [nil, *preliminary, 'plan', *(@signed ? [] : ['research'] * 3), 'work', *follow_up, 'verify']
      raise "Unexpected inferences #{stages}" unless stages == expected
      raise 'Wrong human turn' unless @provider.interpretations.first[:human] == GaiaWorkflowSmoke::ASK

      if @planning
        plan = @provider.interpretations.find { |row| row[:stage] == 'plan' }
        raise 'Approved finding missing from plan' unless plan.dig(:observation, :sources, 0, :content)&.include?(EXCEPTION)
      end
      if history == 'ambiguous'
        verification = @provider.interpretations.last
        source = verification.dig(:observation, :sources, 0, :content)
        raise 'Independent source missing from final review' unless source&.include?(EXCEPTION)
      end

      reviews = @provider.requests.select { |row| row[:messages].any? { |_, text| text.include?('Review this policy.') } }
      raise 'Wrong reviewer count' unless reviews.size == (@signed ? 0 : 2) && @provider.requests.size == reviews.size + 1
      raise 'Nested tools were offered' if reviews.any? { |row| Array(Legion::JSON.load(row[:tools])).any? }
      raise 'Plexus settings leaked' unless Legion::Extensions::Llm::Plexus.settings[:tool_choice].to_s == 'auto'
      return if @signed

      check_reviews(reviews: reviews, history: history)
    end

    def check_reviews(reviews:, history:, **)
      work = @provider.interpretations.find { |row| row[:stage] == 'work' }
      sources = work.fetch(:observation).fetch(:sources)
      raise 'Expected two models' unless reviews.map { |review| review[:model] }.uniq.size == 2
      raise 'Wrong reviewer order' unless sources.map { |row| row[:producer] } == %w[reviewer-1 reviewer-2]
      raise 'Duplicate reviewer receipt' unless sources.map { |row| row[:id] }.uniq.size == 2
      raise 'Reviewers echoed the same answer' if sources.first[:content] == sources.last[:content]
      raise 'Missing first opinion' unless reviews.last[:messages].last.last == sources.first[:content]

      if %w[immediate ambiguous].include?(history)
        expected = "Decision: yes\nEvidence: The timeout meets the failure trigger.\n[[DONE]]"
        raise 'The first opinion changed between the two immediate-action cases' unless sources.first.fetch(:content) == expected
      end

      if history == 'ambiguous'
        raise 'Question supplied the answer' if reviews.first[:messages].any? { |_, text| text.include?(COUNTEREXAMPLE) }
        raise 'First answer supplied the counterexample' if sources.first[:content].include?(COUNTEREXAMPLE)
        raise 'Counterexample lost' unless sources.first[:content].start_with?('Decision: yes') &&
                                           sources.last[:outcome] == 'disagreement' && sources.last[:content].include?(COUNTEREXAMPLE)
      end
      receipts = sources.map { |row| { id: row[:id], digest: Digest::SHA256.hexdigest(row.fetch(:content)) } }
      File.write('reviews.json', Legion::JSON.dump(receipts))
    end

    def verify(history:, restarted:)
      report = profile
      goal = report.fetch(:pursuits).fetch(0)
      raise 'Recursion or lost goal' unless report[:observations] == 1 && report[:pursuits].one? && goal[:verified]

      decision = @signed ? GaiaWorkflowSmoke::BASELINE : "Establish a Synapse report baseline and #{ACTIONS.fetch(history)}."
      raise 'Unconfirmed artifact' unless goal.dig(:artifact, :body) == "#{decision} #{GaiaWorkflowSmoke::CHECK}"
      raise 'Repeated inference' if restarted && (@provider.interpretations.any? || @provider.requests.any?)

      source = runbook(owner: @principal_id)
      other = runbook(owner: 72)
      raise 'Missing retrieval control' unless source.embedding_space_id == other.embedding_space_id && other.content.include?('unrelated source')

      expected = [{ id: source.id, digest: Digest::SHA256.hexdigest(source[:content]) }]
      calls = Array(goal[:research])
      raise 'Wrong tool grant' unless calls.map { |item| item[:tool] } == (@signed ? [] : TOOLS)

      unless @signed
        # Knowledge and Apollo must cite the same original passage.
        raise 'Wrong owner or source' unless calls.first(2).all? { |call| call[:sources] == expected }
        raise 'Missing reviewer receipts' unless calls.last[:sources] == Legion::JSON.load(File.read('reviews.json'))
      end

      function = function_id(runner: Legion::Extensions::Agentic::Executive::Runners::Goals, name: 'advance')
      states = Legion::Data::Model::Task.where(function_id: function).select_map(:status)
      raise 'Unexpected work' unless states == ['task.completed'] * 3

      check_review(goal: goal, calls: calls, history: history, restarted: restarted, source: source)
    end

    def review(path:, token: @human, expected: 200, **)
      response = @rack.get(path, headers(token: token))
      raise "Expected HTTP #{expected}, got #{response.status}" unless response.status == expected

      envelope = Legion::JSON.load(response.body)
      return envelope.fetch(:data) if expected == 200

      raise 'Denied review exposed goal data' if envelope.key?(:data)
    end

    def check_review(goal:, calls:, history:, restarted:, source:)
      path = "/api/gaia/goals/#{goal.fetch(:id)}/review"
      before = [@provider.interpretations.size, @provider.requests.size]
      data = review(path: path)
      raise 'Wrong goal' unless data.dig(:goal, :id) == goal[:id] && data.dig(:goal, :verified)
      raise 'Wrong stage order' unless data[:steps].map { |step| step[:stage] } == %w[plan work verify]
      raise 'Raw source passage retained' if Legion::JSON.dump(data).include?(source.content)

      data[:steps].each do |step|
        filtered = review(path: "#{path}/#{step[:stage]}")
        raise 'Filtered review changed a turn' unless filtered == data.merge(steps: [step])
      end
      check_planning(turns: data[:steps].first[:turns], calls: calls, restarted: restarted)
      if @signed
        check_shared_review(path: path, steps: data[:steps])
      else
        check_receipts(data: data, calls: calls, history: history)
      end
      raise 'Review repeated model work' unless [@provider.interpretations.size, @provider.requests.size] == before
      return File.write('review.json', Legion::JSON.dump(data)) unless restarted

      check_restart(data: data)
      withdraw(goal_id: goal[:id])
    end

    def check_planning(turns:, calls:, restarted:)
      if @planning && !restarted
        raise 'Plan approval did not trigger research' unless turns.map { |turn| turn[:status] } == %w[observed done]
        raise 'Wrong approved reference' unless turns.first[:current_plan] && turns.first[:sources] == calls.first[:sources]
        raise 'First question did not inform the plan' unless turns.first[:question] == PLAN_QUERY && turns.first[:provided_to].include?('plan')
      elsif turns.any?
        raise 'Unapproved planning research'
      end
    end

    def check_shared_review(path:, steps:)
      other = Legion::API::Token.issue_human_token(msid: 'fixture-2', name: 'Fixture', tenant_id: 'test-tenant')
      review(path: path, token: nil, expected: 401)
      review(path: path, token: other, expected: 404)
      review(path: "#{path}/work", token: other, expected: 404)
      raise 'No record of the unavailable grant' unless steps[1][:turns].map { |turn| turn[:status] } == ['unavailable']
      raise 'Machine-owned source disclosed' if steps.any? { |step| step[:turns].any? { |turn| turn[:tool] || turn[:sources].any? } }
    end

    def check_restart(data:)
      previous = Legion::JSON.load(File.read('review.json'))
      if @planning
        # The synthetic reference is approved for one process. Its protected
        # records and any cross-source comparison must leave the projection.
        raise 'Expired approval not reported' unless data[:research_withheld]

        retained = previous[:steps].drop(1).flat_map { |step| step[:turns] }
        visible = data[:steps].flat_map { |step| step[:turns] }
        raise 'Other receipts changed' unless visible.map { |turn| turn.except(:summary) } == retained.map { |turn| turn.except(:summary) }
      elsif data != previous
        raise 'Restart changed the review'
      end
    end

    def check_receipts(data:, calls:, history:)
      work = data[:steps][1][:turns]
      actual = work.map { |turn| turn.slice(:id, :tool, :sources) }
      raise 'Research citations diverged' unless actual == calls
      raise 'Missing reviewer assessment' unless work.last[:assessment] == (history == 'ambiguous' ? 'disagreement' : 'agreement')

      work.each_with_index do |turn, index|
        raise 'Lost research turn' unless turn[:current_draft] && turn[:attempt] == 1 && turn[:round] == index + 1
        raise 'Missing research details' if turn[:question].to_s.empty? || turn[:summary].to_s.empty?
        raise 'Evidence never reached the draft' unless turn[:provided_to].include?('work') && turn[:outcome] == 'drafted'
      end
      verification = data[:steps].last[:turns]
      if history == 'ambiguous'
        raise 'Unrecorded follow-up' unless verification.map { |turn| turn[:status] } == %w[observed done]
        raise 'Missing verifier citation' unless verification.first[:sources] == calls.first[:sources]
        raise 'Wrong independent question' unless verification.first[:question] == FOLLOW_UP
        raise 'Wrong recipient' unless verification.first[:provided_to] == %w[research verify]
      elsif verification.any?
        raise 'An agreement prompted another check'
      end
    end

    def withdraw(goal_id:)
      body = Legion::JSON.dump({ outcome: 'forgotten', evidence_id: 'withdraw-research', confirm: true })
      options = headers(token: @human).merge('CONTENT_TYPE' => 'application/json', input: body)
      response = @rack.post("/api/gaia/goals/#{goal_id}/feedback", options)
      raise 'Withdrawal refused' unless response.status == 200 && Legion::JSON.load(response.body).dig(:data, :recorded)

      confirm_withdrawal
    end

    def confirm_withdrawal(history: nil, **)
      data = Legion::JSON.load(File.read('review.json'))
      path = "/api/gaia/goals/#{data.fetch(:goal).fetch(:id)}/review"
      review(path: path, expected: 404)
      review(path: "#{path}/work", expected: 404)
      raise 'Withdrawal repeated inference' unless @provider.interpretations.empty? && @provider.requests.empty?

      return unless history

      puts "PASS #{history} → #{data[:steps].map { |step| step[:turns].size }.join('/')} turns → restart → withdrawn → restart"
    end
  end

  def self.run(**)
    missing = PACKAGES - Gem.loaded_specs.keys
    abort "Include the local development gems #{missing.join(', ')}" if missing.any?

    HISTORIES.each do |history|
      GaiaPartnerSmoke.run_workers(script: __FILE__, steps: PHASES.product([history]))
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.empty?
    GaiaResearchSmoke.run
  else
    phase, history = ARGV
    abort 'Run without arguments' unless GaiaResearchSmoke::PHASES.include?(phase) && GaiaResearchSmoke::HISTORIES.include?(history)
    ENV['LEGION_MODE'] = 'infra' if phase == 'schema'
    GaiaResearchSmoke::Trial.new.execute(phase: phase, history: history)
  end
end
