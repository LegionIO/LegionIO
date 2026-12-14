# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/messages/lex_register'

RSpec.describe Legion::Extensions do
  let(:message) { instance_double(Legion::Transport::Messages::LexRegister) }
  let(:payload) do
    {
      search: {
        extension_name: 'lex-search',
        class_methods:  { execute: { args: [%i[keyreq query]] } },
        description:    'Search records'
      }
    }
  end

  before do
    described_class.instance_variable_set(
      :@registration_state,
      { pending: {}, published: {}, manifests: {}, generations: Hash.new(0), deferred: false }
    )
    described_class.instance_variable_set(:@registration_publisher, nil)
    allow(Legion::Transport::Messages::LexRegister).to receive(:new).and_return(message)
    allow(message).to receive(:publish).and_return({ accepted: true, status: :accepted })
  end

  after do
    described_class.instance_variable_set(:@registration_state, nil)
    described_class.instance_variable_set(:@registration_publisher, nil)
  end

  describe 'extension registration publication' do
    it 'does not construct or publish requests for nil or empty runner payloads' do
      described_class.send(:queue_extension_registration, gem_name: 'lex-empty', runners: nil)
      described_class.send(:queue_extension_registration, gem_name: 'lex-empty', runners: {})

      described_class.instance_variable_get(:@registration_state)[:deferred] = true
      described_class.send(:queue_extension_registration, gem_name: 'lex-empty-batch', runners: nil)
      described_class.send(:queue_extension_registration, gem_name: 'lex-empty-batch', runners: {})
      described_class.flush_pending_registrations!

      expect(Legion::Transport::Messages::LexRegister).not_to have_received(:new)
      expect(message).not_to have_received(:publish)
    end

    it 'publishes the actual registration payload once for repeated identical content' do
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload.dup)

      expect(Legion::Transport::Messages::LexRegister).to have_received(:new).once.with(
        function: 'save', opts: [hash_including(search: hash_including(extension_name: 'lex-search'))]
      )
      expect(message).to have_received(:publish).once
    end

    it 'publishes changed metadata after suppressing unchanged content' do
      changed = payload.merge(search: payload[:search].merge(description: 'Search everything'))

      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: changed)

      expect(Legion::Transport::Messages::LexRegister).to have_received(:new).twice
      expect(Legion::Transport::Messages::LexRegister).to have_received(:new).with(
        function: 'save', opts: [hash_including(search: hash_including(description: 'Search everything'))]
      )
    end

    it 'retains a failed publication for an explicit retry' do
      allow(message).to receive(:publish).and_return(
        { accepted: false, status: :failed },
        { accepted: true, status: :accepted }
      )

      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      described_class.flush_pending_registrations!

      expect(message).to have_received(:publish).twice
      expect(described_class.runner_manifests(names: ['lex-search']).keys).to eq(['lex-search'])
    end

    it 're-announces unchanged content after a new startup lifecycle' do
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      allow(described_class).to receive(:find_extensions).and_return([])
      allow(described_class).to receive(:group_by_phase).and_return([])
      allow(described_class).to receive(:transition_loaded_extensions)
      allow(described_class).to receive(:load_yaml_agents)
      allow(Legion::Extensions::Catalog).to receive(:flush_persisted_transitions)

      described_class.hook_extensions
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      described_class.flush_pending_registrations!

      expect(message).to have_received(:publish).twice
    end

    it 're-announces unchanged content after a reload lifecycle' do
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      described_class.instance_variable_set(:@extensions, [{ gem_name: 'lex-search' }])
      allow(described_class).to receive(:normalize_lex_name).and_return('lex-search')
      allow(described_class).to receive(:update_extension_handle)
      allow(described_class).to receive(:unregister_capabilities)
      allow(described_class).to receive(:reset_runner_cache)
      allow(described_class).to receive(:refresh_llm_provider_registry)
      allow(described_class).to receive(:latest_installed_version).and_return(nil)
      allow(described_class).to receive(:load_extension) do
        described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
        true
      end

      described_class.reload_extension('lex-search')

      expect(message).to have_received(:publish).twice
    end

    it 'keeps one publisher owner while another load queues the same payload' do
      started = Queue.new
      release = Queue.new
      calls = 0
      allow(message).to receive(:publish) do
        calls += 1
        started << true
        release.pop if calls == 1
        { accepted: true, status: :accepted }
      end

      first = Thread.new do
        described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      end
      started.pop
      second = Thread.new do
        described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      end
      second.join
      release << true
      first.join

      expect(message).to have_received(:publish).once
    end

    it 'publishes a concurrent load arriving as a failed publisher releases ownership' do
      state = described_class.instance_variable_get(:@registration_state)
      checked = Queue.new
      release = Queue.new
      allow(message).to receive(:publish).and_return(
        { accepted: false, status: :failed },
        { accepted: true, status: :accepted }
      )
      allow(state).to receive(:[]).and_wrap_original do |original, key|
        value = original.call(key)
        Thread.current[:registration_retry_checked] = true if key == :retry_requested &&
                                                              value == false && Thread.current[:registration_first_publisher]
        value
      end
      allow(described_class::REGISTRATION_MUTEX).to receive(:synchronize).and_wrap_original do |original, &block|
        value = original.call(&block)
        if Thread.current[:registration_retry_checked]
          Thread.current[:registration_retry_checked] = false
          checked << true
          release.pop
        end
        value
      end
      first = Thread.new do
        Thread.current[:registration_first_publisher] = true
        described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: payload)
      end
      Timeout.timeout(2) { checked.pop }

      changed = payload.merge(search: payload[:search].merge(description: 'Updated during failure'))
      described_class.send(:queue_extension_registration, gem_name: 'lex-search', runners: changed)
      release << true
      first.join(2)

      expect(message).to have_received(:publish).twice
      expect(Legion::Transport::Messages::LexRegister).to have_received(:new).with(
        function: 'save', opts: [hash_including(search: hash_including(description: 'Updated during failure'))]
      )
    ensure
      release << true if release
      first&.join(2)
    end
  end
end
