#!/usr/bin/env ruby
# frozen_string_literal: true

# Run bundle exec ruby scripts/gaia_research_smoke.rb from a development bundle.
# Each installation imports two synthetic Markdown files into isolated SQLite.
# Only the owner's runbook varies. A signed user on a shared listener must
# receive no grant to consult the machine's private documents.
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_workflow_smoke')

module GaiaResearchSmoke
  PACKAGES = (GaiaWorkflowSmoke::PACKAGES + %w[lex-knowledge lex-apollo lex-llm-plexus]).freeze
  PHASES = %w[schema control decide verify].freeze
  TOOLS = %w[legion-knowledge-query-retrieve legion-apollo-knowledge-query_knowledge legion-llm_plexus-deathmatch-request].freeze
  ACTIONS = { 'immediate' => 'begin rollback on a failed health check', 'confirm' => 'wait for a repeat check before rollback' }.freeze

  # Publish two actual SSoT lanes. Only the provider I/O is scripted.
  # The model receives the same request each time and has no database access.
  class Model < GaiaWorkflowSmoke::Model
    include Legion::Logging::Helper

    DIMENSIONS = 1024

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
      return super unless input[:stage] == 'research'

      @interpretations << input
      tool, question = case input.dig(:observation, :tool)
                       when nil then [TOOLS.first, 'What does the private runbook recommend?']
                       when TOOLS.first then [TOOLS[1], "Does the stored report say to #{recommendation(input: input)}?"]
                       when TOOLS[1] then [TOOLS.last, "Review this policy. Should we #{recommendation(input: input)}?"]
                       else ['done', '']
                       end
      Legion::JSON.dump({ action: tool, question: question })
    end

    def answer(messages:, **)
      text = messages.map(&:text).join(' ')
      return super unless text.include?('Review this policy.')

      instruction = ACTIONS.values.find { |action| text.include?(action) }
      raise 'Reviewer lost the source' unless instruction

      "Decision: yes\nEvidence: The report says to #{instruction}.\n[[DONE]]"
    end

    def recommendation(input:)
      text = input.fetch(:observation).fetch(:sources).map { |row| row.fetch(:content) }.join(' ')
      raise 'Another owner entered the prompt' if text.include?('unrelated source')

      ACTIONS.values.find { |action| text.include?(action) } || raise('No recommendation in the tool result')
    end

    def summary(input:, **)
      return GaiaWorkflowSmoke::BASELINE unless input[:observation]

      "Establish a Synapse report baseline and #{recommendation(input: input)}."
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
      start(provider: GaiaResearchSmoke::Model.new, signed: !@control && history == 'signed', packages: PACKAGES)
      return import_runbook(text: 'An unrelated source about the same incident.') if @control

      @human = Legion::API::Token.issue_human_token(msid: 'fixture-1', name: 'Fixture', tenant_id: 'test-tenant') if @signed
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
      Legion::Settings[:rbac][:static_assignments] << { principal_id: 'fixture-1', principal_type: 'human', role: 'model' } if @signed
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
      import_runbook(text: "The runbook says to #{ACTIONS.fetch(history, ACTIONS.values.first)}.")
      data = Legion::JSON.dump({ model: ReviewProvider::MODEL, input: GaiaWorkflowSmoke::ASK, stream: false })
      options = headers(token: @human).merge('CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => SecureRandom.uuid, input: data)
      response = @rack.post('/v1/responses', options)
      raise "Request failed with #{response.status}" unless response.status == 200

      eventually(description: 'Verified research draft') { profile.dig(:pursuits, 0, :verified) }
      check_inference
    end

    def check_inference
      stages = @provider.interpretations.map { |row| row[:stage] }
      raise 'Unexpected inferences' unless stages == [nil, 'plan', *(@signed ? [] : ['research'] * 3), 'work', 'verify']
      raise 'Wrong human turn' unless @provider.interpretations.first[:human] == GaiaWorkflowSmoke::ASK

      reviews = @provider.requests.select { |row| row[:messages].any? { |_, text| text.include?('Review this policy.') } }
      raise 'Wrong reviewer count' unless reviews.size == (@signed ? 0 : 2) && @provider.requests.size == reviews.size + 1
      raise 'Nested tools were offered' if reviews.any? { |row| Array(Legion::JSON.load(row[:tools])).any? }
      raise 'Plexus settings leaked' unless Legion::Extensions::Llm::Plexus.settings[:tool_choice].to_s == 'auto'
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
      raise 'Wrong owner or source' unless calls.first(2).all? { |call| call[:sources] == expected }
      raise 'Missing reviewer receipts' unless @signed || calls.last[:sources].map { |row| row[:id] }.uniq.size == 2

      function = function_id(runner: Legion::Extensions::Agentic::Executive::Runners::Goals, name: 'advance')
      states = Legion::Data::Model::Task.where(function_id: function).select_map(:status)
      raise 'Unexpected work' unless states == ['task.completed'] * 3

      puts "PASS #{history} → restart → #{calls.size} tools → #{goal.dig(:artifact, :body)}" if restarted
    end
  end

  def self.run(**)
    missing = PACKAGES - Gem.loaded_specs.keys
    abort "Include the local development gems #{missing.join(', ')}" if missing.any?

    [*ACTIONS.keys, 'signed'].each do |history|
      GaiaPartnerSmoke.run_workers(script: __FILE__, steps: PHASES.product([history]))
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.empty?
    GaiaResearchSmoke.run
  else
    phase, history = ARGV
    abort 'Run without arguments' unless GaiaResearchSmoke::PHASES.include?(phase) && (GaiaResearchSmoke::ACTIONS.key?(history) || history == 'signed')
    ENV['LEGION_MODE'] = 'infra' if phase == 'schema'
    GaiaResearchSmoke::Trial.new.execute(phase: phase, history: history)
  end
end
