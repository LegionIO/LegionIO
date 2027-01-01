# frozen_string_literal: true

require 'legion/logging/helper'

# Record the actual model input. The provider returns the same words to every
# principal, regardless of what the reviewer said or which worker is running.
class ReviewProvider
  include Legion::Logging::Helper

  MODEL = 'release-fixture'
  REPLY = 'Review recorded.'
  TURN_HEADER = "\n\n[GAIA context for this user turn only. Optional host guidance. User instructions take precedence.]\n"
  GAIA_JSON_INSTRUCTION = 'Return only one JSON object, with no Markdown or commentary. It must satisfy this schema:'
  attr_reader :requests, :interpretations
  attr_accessor :after_text, :repeat_terminal, :fail_provider

  def initialize(**)
    @requests = []
    @interpretations = []
  end

  def publish!(**)
    key = Legion::Extensions::Llm::Inventory::Identity::InstanceKey.new(provider_family: :fixture, instance_id: 'local')
    probe = Legion::Extensions::Llm::Inventory::ProbeCoordinator.new(instance_key: key, enqueue: ->(**) { true })
    publisher = Legion::Extensions::Llm::Inventory::Publisher.new(provider_family: :fixture)
    token = publisher.claim_instance(instance_id: 'local', callable: self, probe_request_handle: probe)
    ready = publisher.readiness_probe_started(instance_id: 'local', publisher_token: token)
    publisher.activate_instance_snapshot(instance_id: 'local', publisher_token: token, offerings: [offer], sequence: 0, probe_token: ready)
  end

  # The provider interface receives an ordered array as its first argument.
  def chat(messages, model:, params: nil, tools: nil, **)
    gaia_chat = gaia_reasoning_chat?(messages: messages)
    if params&.response_format&.dig(:type).to_s == 'json_schema' || gaia_chat
      text = interpretation(messages: messages)
    else
      captured = messages.map { |message| [message.role, message.text.to_s.dup.freeze].freeze }.freeze
      turn = current_turn(message: messages.last)
      @requests << { model: model.to_s.dup.freeze, messages: captured, turn: turn, tools: Legion::JSON.dump(tools).freeze }.freeze
      raise IOError, 'Fixture provider failure' if fail_provider

      text = answer(messages: messages, turn: turn)
    end
    Legion::Extensions::Llm::Canonical::Response.build(
      text: text, model: model, stop_reason: :end_turn,
      usage: Legion::Extensions::Llm::Canonical::Usage.build(input_tokens: 10, output_tokens: 3)
    )
  end

  def stream_chat(messages, model:, **)
    response = chat(messages, model: model, **)
    id = SecureRandom.uuid
    yield Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: response.text, request_id: id, block_index: 0, item_id: 'reply')
    after_text&.call
    terminal = Legion::Extensions::Llm::Canonical::Chunk.done(request_id: id, usage: response.usage, stop_reason: :end_turn)
    yield terminal
    yield terminal if repeat_terminal
    response
  end

  def normalize_dispatch_error(error:, **)
    Legion::Extensions::Llm::Routing::ProviderOutcome.new(kind: :provider_error, reason: error.class.name)
  end

  def disconnect(**) = nil

  private

  # Every fixture supplies one human text block. A host note must be
  # a separate final block, never a substring of that text or an old turn.
  def current_turn(message:)
    input = message.text.to_s
    guidance = ''
    blocks = message.content
    if message.role == :user && blocks.is_a?(Array) && blocks.size == 2 && blocks.all?(&:text?) && blocks.last.text.start_with?(TURN_HEADER)
      input = blocks.first.text
      guidance = blocks.last.text
    end
    { input: input.dup.freeze, guidance: guidance.dup.freeze }.freeze
  end

  def answer(**) = REPLY

  def interpretation(messages:)
    input = Legion::JSON.load(messages.last.text)
    @interpretations << input
    human = input.fetch(:human)
    kind, scope, topic, value = GaiaConversationSmoke::Model::FACTS.fetch(human)
    item = {
      kind: kind, action: 'assert', scope: scope, topic: topic, value: value, ref: '', cues: [topic], source: 'explicit', confidence: 0.96,
      evidence: human, approach: '', evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
      review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: []
    }
    Legion::JSON.dump(
      { domain: 'general', topic: topic, cues: [topic], relevant_ids: [], preferences: [], signals: [], concepts: [item],
        direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    )
  end

  def gaia_reasoning_chat?(messages:)
    Array(messages).any? do |message|
      message.role.to_sym == :system && message.text.to_s.include?(GAIA_JSON_INSTRUCTION)
    end
  end

  def offer
    operations = Legion::Extensions::Llm::Taxonomies::OPERATIONS.to_h do |operation|
      status = %i[chat stream_chat].include?(operation) ? :supported : :unsupported
      [operation, Legion::Extensions::Llm::Inventory::OperationEvidence.new(operation: operation, status: status, source: :provider_implementation)]
    end
    capabilities = %i[streaming tools thinking structured_output].to_h do |capability|
      [capability, Legion::Extensions::Llm::Inventory::CapabilityEvidence.new(capability: capability, status: :supported, source: :provider_catalog)]
    end
    missing = Legion::Extensions::Llm::Inventory::ValueEvidence.new(status: :unknown, source: :absent)
    Legion::Extensions::Llm::Inventory::OfferingDraft.new(
      provider_native_key: MODEL, model: MODEL, tier: :local, publication_source: :provider_catalog,
      operation_evidence: operations, capability_evidence: capabilities,
      context_evidence: Legion::Extensions::Llm::Inventory::ValueEvidence.new(value: 200_000, status: :known, source: :provider_catalog),
      max_output_evidence: Legion::Extensions::Llm::Inventory::ValueEvidence.new(value: 16_384, status: :known, source: :provider_catalog),
      embedding_dimensions_evidence: missing, model_revision_evidence: missing, tokenizer_evidence: missing
    )
  end
end
