#!/usr/bin/env ruby
# frozen_string_literal: true

# From the LegionIO development checkout with the sibling LEXes and legion-llm:
#   bundle exec ruby scripts/gaia_synapse_smoke.rb
#
# Same signed owner, two fresh installations, identical requests and model.
# Only the owner's rating changes. Each phase runs in a separate process with
# isolated SQLite stores, in-process transport, and network access blocked.
# A final question uses a private Unix socket so Puma confirms delivery.
require 'fileutils'
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_workflow_smoke')
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_initiative_smoke')

module GaiaSynapseSmoke
  PHASES = %w[schema learn transfer control recall].freeze
  EXPECTED = { 'helpful' => 'diagnostic_questions', 'unhelpful' => 'checklist' }.freeze
  QUESTION = GaiaInitiativeSmoke::QUESTIONS.fetch('grabado')
  INSTRUCTIONS = 'Responde en español.'

  # Only the current turn's separate context block can supply the answer.
  # The model never receives the expected choice or owner rating.
  class Model < GaiaInitiativeSmoke::Model
    include Legion::Logging::Helper

    EMPTY = 'Sin material previo.'
    attr_reader :recalls

    def initialize(**)
      super
      @recalls = []
    end

    private

    def answer(messages:, model:, **)
      return super if structured?(**) || !messages.last.text.to_s.start_with?(QUESTION)

      @recalls << messages
      blocks = messages.last.content
      context = blocks.last.text if blocks.is_a?(Array) && blocks.size == 2 && blocks.last.text?
      note = GaiaConversationSmoke.prepared_work(turn: { guidance: context.to_s })
      text = note.empty? ? EMPTY : note.lines.first(2).join.strip
      Legion::Extensions::Llm::Canonical::Response.build(
        text: text, usage: ::FakeProvider::Fixtures.usage(input: 40, output: 60), stop_reason: :end_turn, model: model
      )
    end
  end

  class Trial < GaiaWorkflowSmoke::Review
    include Legion::Logging::Helper

    def execute(phase:, vote:, **)
      raise 'Unexpected test workspace' unless File.identical?(Dir.home, Dir.pwd) && File.basename(Dir.pwd).start_with?('gaia-http-')

      copy_for_control if phase == 'control'
      @shared = File.absolute_path('synapse.sqlite3')
      raise 'Unexpected migration state' unless File.exist?(@shared) == (phase != 'schema')

      isolate!
      if phase == 'schema'
        raise 'Missing migrations' unless Legion::Settings[:data][:migrations][:ran]

        return
      end

      start(provider: GaiaSynapseSmoke::Model.new, signed: true)
      @human = Legion::API::Token.issue_human_token(msid: 'fixture-1', name: 'Fixture', tenant_id: 'test-tenant')
      @source = function_id(runner: Legion::Extensions::Agentic::Executive::Runners::Goals, name: 'advance')
      @target = function_id(runner: Legion::Extensions::Synapse::Runners::GaiaReport, name: 'gaia_reflection')
      raise 'Local Executive exposed remotely' if Legion::Data::Model::Function[@source].remote_invocable
      raise 'Report unavailable' unless Legion::Data::Model::Function[@target].remote_invocable

      case phase
      when 'learn' then learn(vote: vote)
      when 'transfer' then transfer(vote: vote)
      when 'control', 'recall' then recall(vote: vote, enabled: phase == 'recall')
      end
    ensure
      stop if @started
      Legion::Data::Connection.shutdown if @connected
    end

    private

    # The previous worker closed both databases. Keep the original turn and
    # receipt history untouched for the enabled run with the same request ID.
    def copy_for_control
      dir = Dir.mktmpdir('gaia-http-control-', Dir.pwd)
      FileUtils.cp(Dir.glob('{local,synapse}.sqlite3*'), dir)
      ENV['HOME'] = dir
      ENV['TMPDIR'] = dir
      Dir.chdir(dir)
    end

    def configure_owner
      Legion::Settings[:api].merge!(enabled: true, bind: '127.0.0.1')
      Legion::Settings[:api][:auth][:enabled] = true
      configure_timer_worker
      grant_model_access
      Legion::Settings[:rbac][:static_assignments] << { principal_id: 'fixture-1', principal_type: 'human', role: 'model' }
      Legion::Settings[:gaia][:learning].merge!(understand_conversations: true, wait_for_interpretation: true, pursue_goals: true)
      Legion::Settings[:extensions][:tick].merge!(heartbeat_interval: 0.4, jitter_enabled: false)
      Legion::Settings[:extensions][:synapse] = { crystallize: { interval_seconds: 1 } }
    end

    def configure_provider(**)
      GaiaPartnerSmoke.configure_provider(callable: @provider)
    end

    def learn(vote:)
      routes = Legion::Data::Model::Synapse::Synapse
      raise 'Expected an empty workflow catalog' unless Legion::Data::Model::Relationship.empty? && routes.empty?

      relationship = Legion::Data::Model::Relationship.create(
        trigger_id: @source, action_id: @target, active: true, allow_new_chains: true,
        conditions: Legion::JSON.dump({ all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }] })
      )
      Legion::Settings[:extensions][:synapse][:crystallize][:relationship_ids] = [relationship.id]
      eventually(description: 'Crystallize enrollment') { routes.where(relationship_id: relationship.id).count == 1 }
      @route = routes.first
      goal = pursue(text: GaiaInitiativeSmoke::FIRST, topic: 'cerámica', approach: 'diagnostic_questions', turn: 1)
      body = Legion::JSON.dump({ outcome: vote, evidence_id: 'owner-rating' })
      response = @rack.post("/api/gaia/goals/#{goal[:id]}/feedback", headers(token: @human).merge('CONTENT_TYPE' => 'application/json', input: body))
      raise 'Rating was not accepted' unless response.status == 200 && Legion::JSON.load(response.body).dig(:data, :recorded)
    end

    def transfer(vote:)
      prior = profile.fetch(:pursuits).fetch(0)
      raise 'Lost rating on restart' unless prior[:outcome] == vote

      @route = Legion::Data::Model::Synapse::Synapse.first
      verify_delivery(turn: 1)
      goal = pursue(text: GaiaInitiativeSmoke::SECOND, topic: 'grabado', approach: EXPECTED.fetch(vote), turn: 2)
      $stdout.write("PASS #{vote} → restart → #{goal[:approach]} · #{goal.dig(:artifact, :title)} · " \
                    "two confirmed follow-ups · routing confidence #{@route.confidence.round(2)}\n")
    end

    def recall(vote:, enabled:)
      Legion::Settings[:llm][:gaia][:advisory_enabled] = false unless enabled
      response = ask_owner
      raise 'Incomplete assistant response' unless response[:status] == 'completed'

      messages = response.fetch(:output).select { |item| item[:role] == 'assistant' }
      text = messages.flat_map { |item| item.fetch(:content) }.filter_map { |part| part[:text] if part[:type] == 'output_text' }
      eventually(description: 'Owner follow-up') { profile[:observations] == 3 }
      goals = profile.fetch(:pursuits)
      goal = goals.find { |item| item[:topic] == 'grabado' }
      raise 'Missing verified work' unless goal && goal[:verified] && goal[:status] == 'ready' && goal[:approach] == EXPECTED.fetch(vote)
      raise 'Recall generated more work' unless goals.size == 2 && @provider.calls.map(&:first) == ['interpret']

      @route = Legion::Data::Model::Synapse::Synapse.first
      verify_delivery(turn: 2)
      expected = goal.fetch(:artifact).fetch_values(:title, :body).join("\n")
      excerpt = GaiaInitiativeSmoke::Model::EXAMPLES.fetch('grabado').fetch(goal[:approach]).fetch(1)
      raise 'Verified work changed on restart' unless expected.include?(excerpt)

      rows = receipts.select { |row| row[:response_id] == response.fetch(:id) }
      verify_projection(expected: expected, enabled: enabled)
      raise 'Wrong assistant output' unless text == [enabled ? expected : GaiaSynapseSmoke::Model::EMPTY]

      if enabled
        verify_receipt(rows: rows, goal: goal)
      elsif rows.any?
        raise 'Disabled advice received credit'
      end
      $stdout.write("PASS #{vote} · advice #{enabled ? 'on' : 'off'} · #{text.first.lines.first.strip} · sent receipts=#{rows.size}\n")
    end

    def verify_projection(expected:, enabled:)
      raise 'Missing or duplicated provider call' unless @provider.recalls.one?

      messages = @provider.recalls.first
      user = messages.last
      raise 'Unexpected conversation replay' unless user.role == :user && messages.one? { |message| message.role == :user }

      parts = user.content.is_a?(Array) ? user.content.map { |block| block.text if block.text? } : [user.text]
      raise 'Human question changed' unless parts.first == QUESTION && parts.size == (enabled ? 2 : 1)
      raise 'Wrong provider guidance' if enabled && !(parts.last.start_with?(ReviewProvider::TURN_HEADER) && parts.last.scan(expected).one?)

      system = messages.filter_map { |message| message.text if message.role == :system }.join("\n")
      raise 'Standing instructions changed' unless system.scan(INSTRUCTIONS).one?
      raise 'Turn guidance reached system' if system.include?(ReviewProvider::TURN_HEADER) || expected.lines.any? { |line| system.include?(line.strip) }
      raise 'Rating or identity reached the answer' if messages.any? { |message| message.text.to_s.match?(/helpful|owner-rating|fixture-1|human:/) }
    end

    def ask_owner
      @finished = Queue.new
      server = Puma::Server.new(self, nil, min_threads: 1, max_threads: 1)
      server.add_unix_listener('review.sock', 0o077)
      server.run
      request = Net::HTTP::Post.new('/v1/responses', 'Content-Type' => 'application/json')
      request['Host'] = 'localhost'
      request['Authorization'] = "Bearer #{@human}"
      request['Connection'] = 'close'
      request['X-Client-Request-Id'] = 'recall-verified-work'
      request['Thread-Id'] = 'same-new-thread'
      request.body = Legion::JSON.dump({ model: 'fake-default', instructions: INSTRUCTIONS, input: QUESTION, stream: false })
      response = exchange(request: request, disconnect: false)
      raise 'Missing authenticated owner' if @finished.pop(timeout: 10).to_s.empty?
      raise "Unexpected recall response #{response.code}" unless response.code == '200'

      Legion::JSON.load(response.body)
    ensure
      server&.stop(true)
    end

    def verify_receipt(rows:, goal:)
      raise 'Missing or duplicate sent receipt' unless rows.one? && rows.first[:delivery_status] == 'sent'

      applied = rows.first.fetch(:adjustment_ids)
      links = rows.first.dig(:selected, :adjustments).select { |item| item[:kind] == 'artifact' && applied.include?(item[:adjustment_id]) }
      fields = %i[goal_id lifetime requested replayable]
      raise 'Wrong work credited' unless links.one? && links.first.values_at(*fields) == [goal.fetch(:id), 'turn', true, false]
    end

    def profile
      response = @rack.get('/api/gaia/mind', headers(token: @human))
      raise 'Owner report unavailable' unless response.status == 200

      Legion::JSON.load(response.body).fetch(:data)
    end

    def post_need(text:, **)
      body = Legion::JSON.dump({ model: 'fake-default', input: text, stream: false })
      options = headers(token: @human).merge('CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => SecureRandom.uuid, input: body)
      ::FakeProvider.reset!
      reply = ::FakeProvider.with_scenario(:text) { @rack.post('/v1/responses', options) }
      raise "Unexpected HTTP reply #{reply.status}" unless reply.status == 200 && Legion::JSON.load(reply.body)[:status] == 'completed'
      raise 'Expected a single client response' unless ::FakeProvider.calls.one?
    end

    def pursue(text:, topic:, approach:, turn:)
      preceding = @route.confidence
      post_need(text: text)
      eventually(description: 'Automatic plan, work and verification') do
        profile.fetch(:pursuits).any? { |goal| goal[:topic] == topic && goal[:verified] }
      end
      eventually(description: 'Confirmed child completion') { @route.refresh.confidence > preceding }
      verify_delivery(turn: turn)
      goal = profile.fetch(:pursuits).find { |item| item[:topic] == topic }
      excerpt = GaiaInitiativeSmoke::Model::EXAMPLES.fetch(topic).fetch(approach).fetch(1)
      raise 'Unexpected approach or work' unless goal[:approach] == approach && goal.dig(:artifact, :body).include?(excerpt)
      raise 'Execution changed the observation count' unless profile[:observations] == turn
      raise 'Unexpected inference stages' unless @provider.calls.map(&:first) == %w[interpret plan work verify]

      goal
    end

    def verify_delivery(turn:)
      parents = Legion::Data::Model::Task.where(function_id: @source).order(:id).all
      children = Legion::Data::Model::Task.where(function_id: @target).order(:id).all
      signals = @route.refresh.signals
      raise 'Wrong number of stages' unless parents.size == 3 * turn && children.size == turn
      raise 'Incomplete workflow' unless (parents + children).all? { |row| row.status == 'task.completed' }
      raise 'Wrong child lineage' unless children.map(&:parent_id) == parents.each_slice(3).map { |jobs| jobs.last.id }
      raise 'Incorrect evaluation count' unless signals.size == parents.size && signals.count { |row| !row.passed_attention } == 2 * turn

      confirmed = signals.select { |row| row.downstream_outcome == 'success' }
      raise 'Unconfirmed or duplicate credit' unless confirmed.map(&:task_id).sort == children.map(&:id) && @route.consecutive_successes == turn
    end
  end

  def self.run(**)
    missing = GaiaWorkflowSmoke::PACKAGES - Gem.loaded_specs.keys
    abort "Include the local development gems #{missing.join(', ')}" if missing.any?
    fixtures = File.join(Gem.loaded_specs.fetch('legion-llm').full_gem_path, 'spec/support/fake_provider.rb')
    abort 'Use the sibling legion-llm checkout to load the deterministic provider fixture.' unless File.file?(fixtures)

    EXPECTED.each_key { |vote| GaiaPartnerSmoke.run_workers(script: __FILE__, steps: PHASES.product([vote])) }
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.empty?
    GaiaSynapseSmoke.run
  elsif ARGV.size == 2 && GaiaSynapseSmoke::PHASES.include?(ARGV.first) && GaiaSynapseSmoke::EXPECTED.key?(ARGV.last)
    ENV['LEGION_MODE'] = 'infra' if ARGV.first == 'schema'
    GaiaSynapseSmoke::Trial.new.execute(phase: ARGV.first, vote: ARGV.last)
  else
    abort 'Run without arguments'
  end
end
