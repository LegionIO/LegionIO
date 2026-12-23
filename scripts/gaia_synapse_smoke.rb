#!/usr/bin/env ruby
# frozen_string_literal: true

# From the LegionIO development checkout with the sibling LEXes and legion-llm:
#   bundle exec ruby scripts/gaia_synapse_smoke.rb
#
# Same signed owner, two fresh installations, identical requests and model.
# Only the owner's rating changes. Each phase runs in a separate process with
# isolated SQLite stores, in-process transport, and network access blocked.
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_workflow_smoke')
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_initiative_smoke')

module GaiaSynapseSmoke
  PHASES = %w[schema learn transfer].freeze
  EXPECTED = { 'helpful' => 'diagnostic_questions', 'unhelpful' => 'checklist' }.freeze

  class Trial < GaiaWorkflowSmoke::Review
    include Legion::Logging::Helper

    def execute(phase:, vote:, **)
      @shared = File.absolute_path('synapse.sqlite3')
      raise 'Unexpected test workspace' unless File.identical?(Dir.home, Dir.pwd) && File.basename(Dir.pwd).start_with?('gaia-http-')
      raise 'Unexpected migration state' unless File.exist?(@shared) == (phase != 'schema')

      isolate!
      if phase == 'schema'
        raise 'Missing migrations' unless Legion::Settings[:data][:migrations][:ran]

        return
      end

      start(provider: GaiaInitiativeSmoke::Model.new, signed: true)
      @human = Legion::API::Token.issue_human_token(msid: 'fixture-1', name: 'Fixture', tenant_id: 'test-tenant')
      @source = function_id(runner: Legion::Extensions::Agentic::Executive::Runners::Goals, name: 'advance')
      @target = function_id(runner: Legion::Extensions::Synapse::Runners::GaiaReport, name: 'gaia_reflection')
      raise 'Local Executive exposed remotely' if Legion::Data::Model::Function[@source].remote_invocable
      raise 'Report unavailable' unless Legion::Data::Model::Function[@target].remote_invocable

      phase == 'learn' ? learn(vote: vote) : transfer(vote: vote)
    ensure
      stop if @started
      Legion::Data::Connection.shutdown if @connected
    end

    private

    def configure_owner
      Legion::Settings[:api].merge!(enabled: true, bind: '127.0.0.1')
      Legion::Settings[:api][:auth][:enabled] = true
      configure_timer_worker
      grant_model_access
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

    def profile
      response = @rack.get('/api/gaia/mind', headers(token: @human))
      raise 'Owner report unavailable' unless response.status == 200

      Legion::JSON.load(response.body).fetch(:data)
    end

    def pursue(text:, topic:, approach:, turn:)
      preceding = @route.confidence
      ingest(turn: { content: text, conversation_id: topic, exchange_id: "need-#{turn}" }, token: @human)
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
