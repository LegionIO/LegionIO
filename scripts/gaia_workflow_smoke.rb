#!/usr/bin/env ruby
# frozen_string_literal: true

# From a LegionIO development checkout run
#   bundle exec ruby scripts/gaia_workflow_smoke.rb
# Use the sibling GAIA, MCP and LEX changes together. The development bundle
# must include every gem in PACKAGES. This is an opt-in check outside CI.
#
# Both installations use the same synthetic owner, request and scripted model.
# Only one has prior task failures. SQLite, actor routing, the technical review,
# HTTP middleware, provider selection, MCP, the job engine and restarts are real.
# The fixture blocks network access and never starts a daemon or listener.
require 'digest/sha2'
require 'securerandom'
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'spec/support/gaia_client_restart/server')

module GaiaWorkflowSmoke
  PACKAGES = %w[lex-lex lex-tasker lex-scheduler lex-conditioner lex-transformer lex-synapse lex-mind-growth
                lex-agentic-learning lex-tick lex-agentic-executive].freeze
  PHASES = %w[schema history decide verify].freeze
  HISTORIES = %w[baseline failures].freeze
  ASK = 'I need a recovery checklist for the Synapse report before the next scheduled delivery.'
  OPERATION = 'Legion::Extensions::Synapse::Runners::Report'
  BASELINE = 'Establish a Synapse report baseline before assuming any failure.'
  CHECK = 'Confirm a successful delivery before closing the recovery checklist.'

  # Both histories run this same provider. It reads counts only from the
  # observation in the work request, never from the database or scenario.
  class Model < ReviewProvider
    include Legion::Logging::Helper

    private

    def interpretation(messages:, **)
      input = Legion::JSON.load(messages.last.text)
      @interpretations << input
      output = case input[:stage]
               when nil then interpret(human: input.fetch(:human))
               when 'plan'
                 { objective: 'Prepare a recovery checklist for the Synapse report', benefit: 'Confirm the next scheduled delivery',
                   steps: ['Measure report failures', 'Check recovery'], criteria: ['Establish a baseline or cite confirmed failures', 'Check delivery'] }
               when 'research'
                 tool = Legion::Extensions::Agentic::Executive::SYNAPSE_REFLECTION
                 if input[:observation] || !input.fetch(:available).include?(tool)
                   { action: 'done', question: '' }
                 else
                   { action: tool, question: 'What happened to the Synapse report?' }
                 end
               when 'work'
                 { title: 'Synapse report recovery checklist', body: "#{summary(input: input)} #{CHECK}" }
               when 'verify'
                 quotes = input.fetch(:artifact).fetch(:body).split(/(?<=\.) /)
                 { passed: quotes.last == CHECK, quotes: quotes, reason: 'The checklist includes a delivery check.' }
               else raise "Unexpected goal stage #{input[:stage]}"
               end
      Legion::JSON.dump(output)
    end

    def interpret(human:, **)
      need = { kind: 'need', action: 'assert', scope: 'standing', topic: 'synapse report', value: 'Synapse report recovery checklist',
               ref: '', cues: %w[synapse report], source: 'explicit', confidence: 0.96, evidence: human }
      { domain: 'general', topic: need[:topic], cues: need[:cues], preferences: [], signals: [], relevant_ids: [], concepts: [need] }
    end

    def summary(input:, **)
      content = input.dig(:observation, :sources, 0, :content)
      return BASELINE unless content

      counts = Legion::JSON.load(content).fetch(:workflow_outcomes_1h)
      "Synapse report has #{counts.fetch(:confirmed_failures)} confirmed failures and #{counts.fetch(:confirmed_successes)} confirmed successes."
    end
  end

  # Use the same model publication and isolated Data connection as the
  # host's restart suite. Only the extension and local job phases run.
  class Review < ReviewServer
    include Legion::Logging::Helper

    def execute(phase:, history:, **)
      @failed = history == 'failures'
      @shared = File.absolute_path('workflow.sqlite3')
      raise 'Unexpected workspace' unless File.exist?(@shared) == (phase != 'schema')

      isolate!
      if phase == 'schema'
        raise 'Missing migrations' unless Legion::Settings[:data][:migrations][:ran]

        return
      end

      start
      case phase
      when 'history' then establish
      when 'decide' then decide
      when 'verify' then verify
      end
      detail = @failed ? 'two failures, one scoped tool result and a scheduled recovery' : 'baseline checklist without a workflow lookup'
      puts "PASS #{history} #{phase}#{" — #{detail}" if phase == 'verify'}"
    ensure
      stop if @started
      Legion::Data::Connection.shutdown if @connected
    end

    private

    def start(provider: GaiaWorkflowSmoke::Model.new, signed: false, packages: PACKAGES, **)
      require 'legion/crypt'
      require 'legion/transport/connection'
      require 'legion/gaia'
      require 'legion/mcp'
      require 'legion/api/default_settings'
      require 'legion/identity/middleware'
      require 'rack/mock'

      raise 'Expected local transport' unless Legion::Transport::Connection.lite_mode?

      Legion::Settings.register_library(:extensions, Legion::Service::Settings.extensions)
      Legion::Settings[:extensions][:blocked] = Gem.loaded_specs.keys.grep(/\Alex-/) - packages
      raise 'Unexpected extension set' unless Legion::Extensions.find_extensions.map { |row| row[:gem_name] }.sort == packages.sort

      Legion::Settings[:client][:name] = 'workflow-fixture'
      Legion::Settings[:crypt][:cluster_secret] = SecureRandom.hex(32)
      Legion::Transport::Connection.setup
      Legion::Data::Local.setup(database: File.absolute_path('local.sqlite3'))
      Legion::Apollo::Local.start
      @provider = provider
      @signed = signed
      configure_owner
      configure_provider
      Legion::Service.mount_api_identity(api_settings: Legion::Settings[:api])
      @rack = Rack::MockRequest.new(Legion::API)
      @started = true
      Legion::Service.allocate.extend(GaiaWorkflowSmoke::Host).boot_fixture
    end

    def configure_owner
      api = Legion::Settings[:api]
      api.merge!(enabled: true, bind: '127.0.0.1')
      api[:auth][:enabled] = false
      Legion::Identity::Process.bind!(nil, { id: 'fixture', canonical_name: 'fixture', kind: :human, source: :local })
      @owner = Legion::Identity::Middleware.system_principal(bind: api[:bind]).to_caller_hash.fetch(:requested_by).fetch(:principal_id)
      configure_timer_worker
      grant_model_access
      Legion::Settings[:rbac][:static_assignments] << { principal_id: @owner, principal_type: 'human', role: 'model' }
      Legion::Settings[:gaia][:learning].merge!(wait_for_interpretation: true, pursue_goals: true)
    end

    def stop
      Legion::TaskOutcomeObserver.shutdown
      raise 'Job engine did not drain' if Legion::Extensions.shutdown == :quiescing

      Legion::Gaia.shutdown
      Legion::LLM.shutdown
      Legion::Transport::Connection.shutdown
      Legion::Apollo::Local.shutdown
      Legion::Data::Local.shutdown
    end

    def post_json(path:, data:, expected:, **)
      response = @rack.post(path, 'CONTENT_TYPE' => 'application/json', 'HTTP_HOST' => 'localhost',
                                 'HTTP_X_CLIENT_REQUEST_ID' => SecureRandom.uuid, input: Legion::JSON.dump(data))
      raise "HTTP #{response.status} for #{path}" unless response.status == expected

      Legion::JSON.load(response.body)
    end

    def establish
      # A missing report is deliberate. Both the stored relationship and
      # its real Synapse evaluation must succeed before the target can fail.
      relationship = Legion::Data::Model::Relationship.create(
        trigger_id: function_id(runner: Legion::Extensions::Synapse::Runners::GaiaReport, name: 'gaia_summary'),
        action_id: function_id(runner: Legion::Extensions::Synapse::Runners::Report, name: 'report'),
        active: true, allow_new_chains: true, conditions: Legion::JSON.dump({ all: [{ fact: 'results.success', operator: 'is_true' }] }),
        engine: 'static', transformation: Legion::JSON.dump({ synapse_id: -1 })
      )
      Legion::Extensions::Synapse::Helpers::RelationshipWrapper.wrap(relationship)
      return unless @failed

      2.times do
        data = { runner_class: Legion::Extensions::Synapse::Runners::GaiaReport.name, function: 'gaia_summary', args: {} }
        parent = post_json(path: '/api/tasks', data: data, expected: 201).fetch(:data)
        children = Legion::Data::Model::Task.where(parent_id: parent.fetch(:task_id))
        child = children.first
        raise 'Expected exactly one failed destination' unless child && children.count == 1 && child.status == 'task.failed' &&
                                                               child.function_id == relationship.action_id

        # A duplicate delivery must leave the original child intact.
        Legion::Transport::Messages::CheckSubtask.new(runner_class: data[:runner_class], function: data[:function],
                                                      result: parent.fetch(:result), task_id: parent.fetch(:task_id)).publish!
        raise 'Replayed subtask changed its destination' unless children.select_map(:id) == [child.id]
      end
      eventually(description: 'Two failed reports') { trials.count == 2 }
    end

    def function_id(runner:, name:, **)
      registered = Legion::Data::Model::Runner.first(namespace: runner.name)
      Legion::Data::Model::Function.first(runner_id: registered.id, name: name).id
    end

    def trials
      history = Legion::Extensions::Agentic::Learning::OutcomeListener::Client.new.technical_outcomes
      history.fetch(:outcomes).select { |row| row[:runner_class] == OPERATION && row[:function] == 'report' }
    end

    def agenda
      Legion::Extensions::MindGrowth::Runners::DreamIdeation.dream_agenda_items(technical_only: true)
    end

    def profile
      Legion::Gaia.mind_report(identity: @owner)
    end

    def decide
      raise 'Technical evidence created a personal goal' unless Array(profile[:pursuits]).empty?

      if @failed
        items = agenda.fetch(:items)
        ids = trials.map { |row| row[:id] }
        raise 'Missing technical evidence' unless ids.uniq.size == 2 && items.one? &&
                                                  items.first.dig(:content, :evidence, :evidence_ids).sort == ids.sort
      end
      post_json(path: '/v1/responses', data: { model: ReviewProvider::MODEL, input: ASK, stream: false }, expected: 200)
      eventually(description: 'Goal verification') { profile.dig(:pursuits, 0, :verified) }
      check_goal
      drafts = @provider.interpretations.select { |frame| frame[:stage] == 'work' }
      raise 'Unexpected number of drafts' unless drafts.one?

      source = drafts.first.dig(:observation, :sources, 0)
      if @failed
        counts = Legion::JSON.load(source.fetch(:content)).fetch(:workflow_outcomes_1h)
        raise 'Wrong evidence returned' unless counts == { runner: OPERATION, function: 'report', confirmed_failures: 2, confirmed_successes: 0 }

        digest = Digest::SHA256.hexdigest(source[:content])
        raise 'Citation lost' unless profile.dig(:pursuits, 0, :research, 0, :sources) == [{ id: source[:id], digest: digest }]
      elsif source
        raise 'Unexpected evidence in control'
      end
    end

    def check_goal
      report = profile
      goal = report.fetch(:pursuits).first
      expected = @failed ? 'Synapse report has 2 confirmed failures and 0 confirmed successes.' : BASELINE
      raise 'Wrong or duplicated goal' unless report[:observations] == 1 && report[:pursuits].one? && goal[:verified] &&
                                              goal.dig(:artifact, :body) == "#{expected} #{CHECK}"

      calls = Array(goal[:research]).map { |row| row[:tool] }
      expected_tools = @failed ? [Legion::Extensions::Agentic::Executive::SYNAPSE_REFLECTION] : []
      raise 'Wrong tool history' unless calls == expected_tools
    end

    def verify
      check_goal
      if @failed
        synapse = Legion::Data::Model::Synapse::Synapse.first
        claims = synapse.signals
        raise 'Missing or duplicate outcomes' unless claims.map(&:downstream_outcome) == %w[failed failed] && claims.map(&:task_id).uniq.size == 2

        claims.each do |claim|
          Legion::Events.emit('task.failed', task_id: claim.task_id, runner_class: claim.target_runner_class,
                              function: claim.target_function, status: 'task.failed')
        end
        # A real scheduled successful lookup closes the two-failure episode.
        Legion::Extensions::Scheduler::Data::Model::Schedule.create(
          name: 'recovery', function_id: synapse.target_function_id, interval: 300,
          created: Time.now - 5, payload: Legion::JSON.dump({ synapse_id: synapse.id })
        )
        eventually(description: 'Scheduled recovery') { agenda.fetch(:recoveries).one? }
        evidence = trials
        review = agenda
        raise 'Replayed a failure or lost recovery' unless evidence.map { |row| row[:success] } == [false, false, true] && review.fetch(:items).empty?

        repair = review.fetch(:recoveries).first
        failures = evidence.first(2).map { |row| row[:id] }.sort
        raise 'Wrong recovery source' unless repair[:recovery_id] == evidence.last[:id] && repair[:evidence_ids].sort == failures
      end
      advance = function_id(runner: Legion::Extensions::Agentic::Executive::Runners::Goals, name: 'advance')
      statuses = Legion::Data::Model::Task.where(function_id: advance).select_map(:status)
      raise 'Goal work was missed or repeated' unless statuses == Array.new(3, 'task.completed') && @provider.interpretations.empty?

      check_goal
    end

    def eventually(description:, **)
      300.times do
        return if yield

        sleep 0.1
      end
      raise "#{description} timed out"
    end
  end

  # Skip listener and infrastructure startup. These methods are the host's
  # actual boot phases, including the operator-owned MCP grant.
  module Host
    include Legion::Logging::Helper

    def boot_fixture(**)
      @api_enabled = true
      @gaia_requested = true
      setup_dispatch
      setup_rbac
      setup_gaia
      load_extensions
      register_loaded_extensions(transport: true, db_available: true)
      setup_task_outcome_observer
      register_core_tools
      Legion::MCP::Server.rebuild_tool_registry
    end
  end

  def self.run(**)
    missing = PACKAGES - Gem.loaded_specs.keys
    abort "Include the local development gems #{missing.join(', ')}" if missing.any?

    HISTORIES.each do |history|
      GaiaPartnerSmoke.run_workers(script: __FILE__, steps: PHASES.product([history]))
    end
  end

  def self.worker(phase:, history:, **)
    unless HISTORIES.include?(history) && PHASES.include?(phase) && File.identical?(Dir.home, Dir.pwd) && File.basename(Dir.pwd).start_with?('gaia-http-')
      abort 'Run without arguments'
    end
    ENV['LEGION_MODE'] = 'infra' if phase == 'schema'
    GaiaWorkflowSmoke::Review.new.execute(phase: phase, history: history)
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.empty?
    GaiaWorkflowSmoke.run
  else
    GaiaWorkflowSmoke.worker(phase: ARGV.first, history: ARGV.last)
  end
end
