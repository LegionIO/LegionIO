# frozen_string_literal: true

require 'spec_helper'
require 'legion/task_outcome_observer'

RSpec.describe Legion::TaskOutcomeObserver do
  before do
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:debug)
    allow(Legion::Logging).to receive(:warn)
    # Clear event handlers between tests
    Legion::Events.instance_variable_set(:@listeners, Hash.new { |h, k| h[k] = [] })
    described_class.instance_variable_set(:@meta_learning_client, nil)
    described_class.instance_variable_set(:@learning_domain_map, nil)
  end

  describe '.setup' do
    it 'registers event handlers for task.completed and task.failed' do
      described_class.setup
      listeners = Legion::Events.instance_variable_get(:@listeners)
      expect(listeners['task.completed']).not_to be_empty
      expect(listeners['task.failed']).not_to be_empty
    end
  end

  describe '.enabled?' do
    it 'returns true by default' do
      allow(Legion::Settings).to receive(:dig).with(:task_outcome_observer).and_return(nil)
      expect(described_class.enabled?).to be true
    end

    it 'returns false when disabled in settings' do
      allow(Legion::Settings).to receive(:[]).with(:task_outcome_observer).and_return({ enabled: false })
      expect(described_class.enabled?).to be false
    end
  end

  describe 'event handling' do
    before { described_class.setup }

    it 'handles task.completed events' do
      payload = { task_id: 'abc', runner_class: 'Legion::Extensions::Node::Runners::Node', function: 'heartbeat' }
      expect { Legion::Events.emit('task.completed', **payload) }.not_to raise_error
    end

    it 'handles task.failed events' do
      payload = { task_id: 'def', runner_class: 'Legion::Extensions::Github::Runners::Issues', function: 'create' }
      expect { Legion::Events.emit('task.failed', **payload) }.not_to raise_error
    end

    it 'excludes private goals and checks from generic learning and publication' do
      task = { task_id: 'a', runner_class: 'Legion::Extensions::Node::Runners::Node', function: 'heartbeat' }
      expect(described_class).not_to receive(:record_learning)
      expect(described_class).not_to receive(:publish_lesson)
      [{ gaia_private: true }, { 'metadata' => { 'access_scope' => 'private' } },
       { context: { incognito: true } }, { source_channel: 'gaia' }, { 'source_channel' => ' GAIA ' },
       { metadata: { access_scope: 'Team ' } }, { tags: ['partner:private'] }].each do |private_scope|
        described_class.send(:handle_outcome, task.merge(private_scope), success: true)
      end
    end

    it 'ignores internal runner completions without task ids' do
      client = instance_double('meta_client', create_learning_domain: { id: 'dom-123' }, record_learning_episode: true)
      client_class = Class.new
      allow(client_class).to receive(:new).and_return(client)
      stub_const('Legion::Extensions::Agentic::Learning::MetaLearning::Client', client_class)
      stub_const('Legion::Apollo', Module.new { def self.ingest(**) = nil })
      expect(Legion::Apollo).not_to receive(:ingest)

      payload = { runner_class: 'Legion::Extensions::Mesh::Runners::Mesh', function: 'publish_gossip' }
      Legion::Events.emit('task.completed', **payload)

      expect(client).not_to have_received(:create_learning_domain)
      expect(client).not_to have_received(:record_learning_episode)
    end
  end

  describe 'native technical outcomes' do
    let(:job) { stub_const('OrchardJob', Module.new { def self.water(**) = { success: false } }) }
    let(:learning) { Legion::Extensions::Agentic::Learning }
    let(:state) { learning::OutcomeListener::Helpers::ListenerState }
    let(:config) { learning.default_settings.merge(write_to_apollo: false) }

    before do
      require 'legion/extensions/agentic/learning/outcome_listener'
      allow(learning).to receive(:settings).and_return(config)
      allow(state).to receive(:processed_outcomes).and_return({})
      allow(Legion::Extensions).to receive(:extension_handle).with('lex-agentic-learning').and_return(double(dispatchable?: true))
      allow(Legion::Runner::Status).to receive(:update)
      allow(Legion::Dispatch).to receive(:submit).and_yield.and_return(true)
      described_class.setup
    end

    after { described_class.shutdown }

    def fail_job(id:, **fields)
      Legion::Runner.run(runner_class: job, function: :water, task_id: id, args: fields, generate_task: false, check_subtask: false)
    end

    it 'keeps one listener and one technical failure after setup, duplicate delivery and reload' do
      described_class.setup
      expect(Legion::Events.listeners['task.failed'].size).to eq(1)
      expect(described_class).not_to receive(:publish_lesson)
      expect(described_class).not_to receive(:record_learning)
      2.times { fail_job(id: 175) }
      described_class.shutdown
      expect(Legion::Events.listeners['task.failed']).to be_empty
      fail_job(id: 176)
      described_class.setup
      fail_job(id: 175)
      expect(state.processed_outcomes.size).to eq(1)
      expect(state.processed_outcomes.values.first).to include(outcome: false, evidence: :technical_execution)
    end

    it 'copies the supplied producer identity and refuses conflicting aliases without replacing it' do
      listener = learning::OutcomeListener::Runners::OutcomeListener
      received = []
      allow(listener).to receive(:process_outcome) { |**fields|
        received << fields
        { success: true }
      }
      event = { task_id: 812, runner_class: job.name, function: 'water', status: 'task.failed', attempt_id: 'owner-attempt',
                event_id: 'c' * 64, task_reference: { task_id: 812, attempt_id: 'owner-attempt', scope_sha256: 'd' * 64 } }
      described_class.send(:handle_outcome, event.merge('event_id' => event[:event_id], message_id: event[:event_id]), success: false)
      expect(received.size).to eq(1)
      expect(received.first).to include(message_id: event[:event_id], task_reference: event[:task_reference])
      expect(received.first).not_to have_key(:event_id)
      rejected = described_class.send(:handle_outcome, event.merge('message_id' => 'f' * 64), success: false)
      expect(rejected).to include(observed: false, reason: :identity_conflict)
      expect(received.size).to eq(1)
      empty = event.merge(task_reference: event[:task_reference].merge(attempt_id: ''), attempt_id: '')
      expect(described_class.send(:handle_outcome, empty, success: false)).to include(observed: false, reason: :invalid_task_reference)
    end

    it 'refuses explicit false identity values before dispatch for symbol and string aliases' do
      event = { task_id: 813, runner_class: job.name, function: 'water', status: 'task.failed' }
      expect(Legion::Dispatch).not_to receive(:submit)
      expect(learning::OutcomeListener::Runners::OutcomeListener).not_to receive(:process_outcome)
      identities = [{ event_id: false }, { 'event_id' => false }, { message_id: false }, { 'message_id' => false },
                    { event_id: false, 'event_id' => false, message_id: false, 'message_id' => false }]

      identities.each do |identity|
        result = described_class.send(:handle_outcome, event.merge(identity), success: false)
        expect(result).to include(success: false, observed: false, reason: :invalid_event_id)
      end
    end

    it 'refuses unequal identity aliases without dispatching or inventing a replacement' do
      event = { task_id: 814, runner_class: job.name, function: 'water', status: 'task.failed' }
      expect(Legion::Dispatch).not_to receive(:submit)
      [{ event_id: false, 'event_id' => 'native-id' }, { 'message_id' => false, event_id: 'native-id' },
       { event_id: nil, 'message_id' => 'native-id' }].each do |identity|
        expect(described_class.send(:handle_outcome, event.merge(identity), success: false))
          .to include(success: false, observed: false, reason: :identity_conflict)
      end
    end

    it 'retains legacy identity for missing or nil fields and exact valid symbol or string aliases' do
      listener = learning::OutcomeListener::Runners::OutcomeListener
      received = []
      allow(listener).to receive(:process_outcome) { |**fields| received << fields }
      event = { task_id: 815, runner_class: job.name, function: 'water', status: 'task.failed' }

      [{}, { event_id: nil }, { 'message_id' => nil }, { event_id: nil, 'event_id' => nil, message_id: nil }].each do |identity|
        described_class.send(:handle_outcome, event.merge(identity), success: false)
      end
      expect(received.size).to eq(4)
      expect(received.map { |receipt| receipt[:message_id] }.uniq).to contain_exactly(a_string_matching(/\A[0-9a-f]{64}\z/))
      expect(received.any? { |receipt| receipt.key?(:task_reference) }).to be(false)

      [{ event_id: 'native-id' }, { 'message_id' => 'native-id' },
       { event_id: 'native-id', 'event_id' => 'native-id', message_id: 'native-id' }].each do |identity|
        described_class.send(:handle_outcome, event.merge(identity), success: false)
      end
      expect(received.last(3).map { |receipt| receipt[:message_id] }).to eq(['native-id'] * 3)
    end

    it 'recognizes a replay after the daemon ID changes without discarding a genuine retry or recovery' do
      kwargs = { runner_class: job, function: :water, task_id: 291, tenant_id: 'orchard', attempt_id: 1,
                 generate_task: false, check_subtask: false }
      allow(Legion).to receive(:instance_id).and_return('first-boot')
      Legion::Runner.run(**kwargs)
      allow(Legion).to receive(:instance_id).and_return('second-boot')
      Legion::Runner.run(**kwargs)
      expect(state.processed_outcomes.size).to eq(1)

      Legion::Runner.run(**kwargs, attempt_id: 2)
      Legion::Runner.run(**kwargs, tenant_id: 'garden')
      expect(state.processed_outcomes.size).to eq(3)
      allow(job).to receive(:water).and_return(success: true)
      Legion::Runner.run(**kwargs)
      expect(state.processed_outcomes.size).to eq(4)
    end

    it 'conditionally projects a committed-owner Factory failure receipt without claiming a current attempt issuer' do
      require 'tmpdir'
      require 'legion/extensions/factory'

      generator = Module.new do
        def self.generate(**) = { success: false, reason: :llm_unavailable }
      end
      stub_const('Legion::Extensions::Codegen::Runners::FromGap', generator)
      expect(generator).to receive(:generate).once.and_call_original
      config[:write_to_apollo] = true
      ordinary_event = nil
      allow(Legion::Events).to receive(:emit).and_wrap_original do |original, name, **event|
        if name == 'task.failed' && event[:runner_class] == Legion::Extensions::Factory::Runners::Factory.name && !event[:event_id]
          ordinary_event = event
        else
          original.call(name, **event)
        end
      end
      stored = []
      stub_const('Legion::Apollo::Local', Module.new)
      allow(Legion::Apollo::Local).to receive_messages(
        started?:      true,
        query_by_tags: { success: true, complete: true, results: [], count: 0, publication_head: nil, publication_receipt: nil }
      )
      allow(Legion::Apollo::Local).to receive(:ingest) do |**fields|
        if fields[:publication]
          lesson = Legion::JSON.load(fields.fetch(:content))
          expect(fields[:publication]).to eq(event_id: lesson.fetch(:event_id), task_reference: lesson.fetch(:task_reference), predecessor_event_id: nil)
        end
        stored << fields
        { success: true, id: 1, mode: :local, publication_status: :accepted }
      end

      Dir.mktmpdir('factory-outcome-') do |directory|
        specification = File.join(directory, 'spec.md')
        File.write(specification, "# Delivery\n\n## Requirements\n\n- Produce one artifact\n")
        Legion::Settings.with_overlay(data: { adapter: 'sqlite', creds: { database: 'private-database' } }) do
          result = Legion::Runner.run(
            runner_class: Legion::Extensions::Factory::Runners::Factory, function: :run_pipeline,
            task_id: 301, tenant_id: 'private-tenant', attempt_id: 'attempt-1',
            args: { spec_path: specification, output_dir: directory }, generate_task: false, check_subtask: false
          )
          expect(result).to include(success: false, status: 'task.failed')
          expect(result.dig(:result, :gate_result, :reason)).to eq(:generation_failed)
          expect(ordinary_event).not_to have_key(:event_id)
          expect(ordinary_event).not_to have_key(:task_reference)
          # Conditional consumer fixture at the real post-commit event seam.
          # Current released Task/Tasker does not create this native claim.
          scope = Digest::SHA256.hexdigest(Legion::JSON.dump(%w[sqlite private-database private-tenant]))
          reference = { task_id: 301, attempt_id: 'attempt-1', scope_sha256: scope }
          Legion::Events.emit('task.failed', **ordinary_event, event_id: 'e' * 64, task_reference: reference)
        end
        expect(stored.size).to eq(1)
        lesson = Legion::JSON.load(stored.first.fetch(:content))
        expect(stored.first).to include(source_channel: 'task_outcome', scope: :local, access_scope: 'private')
        scope = Digest::SHA256.hexdigest(Legion::JSON.dump(%w[sqlite private-database private-tenant]))
        reference = { task_id: 301, attempt_id: 'attempt-1', scope_sha256: scope }
        expect(lesson).to include(outcome_code: 'generation_failed', task_reference: reference)
        expect(lesson[:event_id]).to match(/\A[0-9a-f]{64}\z/)
        expect(stored.first[:content]).not_to include(directory, 'private-database', 'private-tenant')
      end
    end

    it 'keeps current ordinary model learning without upgrading caller attempt fields to durable proof' do
      config[:write_to_apollo] = true
      stub_const('Legion::Apollo::Local', Module.new)
      allow(Legion::Apollo::Local).to receive(:ingest)
      listener = learning::OutcomeListener::Runners::OutcomeListener
      responses = []
      observed = []
      allow(listener).to receive(:process_outcome).and_wrap_original do |original, **fields|
        observed << fields
        responses << original.call(**fields)
        responses.last
      end
      events = []
      Legion::Events.on('task.failed') { |event| events << event }
      result = Legion::Settings.with_overlay(data: { connected: false }) do
        Legion::Runner.run(runner_class: job, function: :water, task_id: 911, args: {}, attempt_id: 'parent-attempt',
                           execution_token: 'publish-token', event_id: 'b' * 64,
                           task_reference: { task_id: 911, attempt_id: 'parent-attempt', scope_sha256: 'a' * 64 },
                           generate_task: false, check_subtask: false)
      end

      expect(result).to include(success: false, status: 'task.failed', task_id: 911)
      expect(events.last).not_to have_key(:event_id)
      expect(events.last).not_to have_key(:task_reference)
      expect(observed.last).not_to have_key(:task_reference)
      expect(observed.last).not_to have_key(:outcome_code)
      expect(responses.last).to include(success: true, lesson_status: :unavailable)
      expect(state.processed_outcomes.values.first).to include(outcome: false, evidence: :technical_execution)
      expect(Legion::Apollo::Local).not_to have_received(:ingest)
    end

    it 'does not dispatch private, unlinked, recursive, or disabled outcomes' do
      fail_job(id: 1, gaia_private: true)
      fail_job(id: 2, metadata: { access_scope: 'private' })
      fail_job(id: 3, context: { source_channel: 'gaia' })
      fail_job(id: nil)
      listener = learning::OutcomeListener::Runners::OutcomeListener
      Legion::Events.emit('task.completed', task_id: 4, runner_class: listener.name, function: 'process_outcome')
      config[:outcome_listener][:enabled] = false
      fail_job(id: 5)
      expect(Legion::Dispatch).not_to have_received(:submit)
      expect(state.processed_outcomes).to be_empty
    end

    it 'limits concurrent handoffs and releases a slot when delivery finishes' do
      jobs = []
      config[:outcome_listener][:history_limit] = 1
      allow(Legion::Dispatch).to receive(:submit) do |&block|
        jobs << block
        true
      end
      fail_job(id: 6)
      fail_job(id: 6)
      fail_job(id: 7)
      expect(jobs.size).to eq(1)
      jobs.shift.call
      fail_job(id: 7)
      expect(jobs.size).to eq(1)
      jobs.shift.call
      expect(state.processed_outcomes.size).to eq(1)
    ensure
      jobs.each(&:call)
    end
  end

  describe '.derive_domain' do
    it 'extracts snake_case domain from class name' do
      expect(described_class.send(:derive_domain, 'Legion::Extensions::Node::Runners::Node')).to eq('node')
    end

    it 'handles camelCase runner names' do
      expect(described_class.send(:derive_domain, 'Legion::Extensions::Github::Runners::PullRequests')).to eq('pull_requests')
    end
  end

  describe '.record_learning' do
    it 'does not raise when MetaLearning is not defined' do
      expect { described_class.send(:record_learning, domain: 'test', success: true) }.not_to raise_error
    end

    it 'uses the meta learning client when available' do
      client = instance_double('meta_client', create_learning_domain: { id: 'dom-123' }, record_learning_episode: true)
      client_class = Class.new
      allow(client_class).to receive(:new).and_return(client)
      stub_const('Legion::Extensions::Agentic::Learning::MetaLearning::Client', client_class)

      described_class.send(:record_learning, domain: 'test', success: true)

      expect(client).to have_received(:create_learning_domain).with(name: 'test')
      expect(client).to have_received(:record_learning_episode).with(domain_id: 'dom-123', success: true)
    end
  end

  describe '.publish_lesson' do
    it 'does not raise when Apollo is not defined' do
      hide_const('Legion::Apollo') if defined?(Legion::Apollo)
      expect do
        described_class.send(:publish_lesson, runner: 'Test', function: 'run', success: true)
      end.not_to raise_error
    end

    it 'calls Apollo.ingest when available' do
      stub_const('Legion::Apollo', Module.new do
        def self.respond_to?(name, *)
          name == :ingest ? true : super
        end

        def self.ingest(**) = nil
      end)

      expect(Legion::Apollo).to receive(:ingest).with(hash_including(
                                                        knowledge_domain: 'operational',
                                                        source_agent:     'system:task_observer'
                                                      ))
      described_class.send(:publish_lesson, runner: 'Test::Runners::Foo', function: 'bar', success: true)
    end
  end

  describe '.setup_llm_reflection_hook' do
    it 'does not raise when LLM is not defined' do
      hide_const('Legion::LLM') if defined?(Legion::LLM)
      expect { described_class.send(:setup_llm_reflection_hook) }.not_to raise_error
    end
  end
end
