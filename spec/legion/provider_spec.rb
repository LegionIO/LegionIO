# frozen_string_literal: true

require 'spec_helper'
require 'legion/provider'

RSpec.describe Legion::Provider do
  before do
    Legion::Provider::Registry.reset!
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:debug)
    allow(Legion::Logging).to receive(:warn)
  end

  after { Legion::Provider::Registry.reset! }

  describe 'DSL' do
    it 'declares provides, depends_on, and adapters' do
      klass = Class.new(described_class) do
        provides :test_component
        depends_on :settings
        adapters lite: 'legion/crypt/mock_vault', full: 'legion/crypt'
      end

      expect(klass.provides).to eq(:test_component)
      expect(klass.depends_on).to eq([:settings])
      expect(klass.adapters[:lite]).to eq('legion/crypt/mock_vault')
    end

    it 'defaults depends_on to empty array' do
      klass = Class.new(described_class) { provides :standalone }
      expect(klass.depends_on).to eq([])
    end
  end

  describe 'auto-registration' do
    it 'registers subclasses in the Registry' do
      Class.new(described_class) { provides :auto_registered }
      expect(Legion::Provider::Registry.providers).to have_key(:auto_registered)
    end
  end
end

RSpec.describe Legion::Provider::Registry do
  before do
    described_class.reset!
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:debug)
    allow(Legion::Logging).to receive(:warn)
  end

  after { described_class.reset! }

  describe '.boot_order' do
    it 'returns topologically sorted provider keys' do
      Class.new(Legion::Provider) { provides :settings }
      Class.new(Legion::Provider) do
        provides :crypt
        depends_on :settings
      end
      Class.new(Legion::Provider) do
        provides :transport
        depends_on :settings, :crypt
      end

      order = described_class.boot_order
      expect(order.index(:settings)).to be < order.index(:crypt)
      expect(order.index(:crypt)).to be < order.index(:transport)
    end

    it 'raises CyclicDependencyError on cycles' do
      Class.new(Legion::Provider) do
        provides :alpha
        depends_on :beta
      end
      Class.new(Legion::Provider) do
        provides :beta
        depends_on :alpha
      end

      expect { described_class.boot_order }.to raise_error(Legion::Provider::CyclicDependencyError)
    end

    it 'raises MissingDependencyError for unregistered dependencies' do
      Class.new(Legion::Provider) do
        provides :orphan
        depends_on :nonexistent
      end

      expect { described_class.boot_order }.to raise_error(
        Legion::Provider::MissingDependencyError, /nonexistent/
      )
    end
  end

  describe '.boot!' do
    it 'calls boot on each provider in order' do
      booted = []

      Class.new(Legion::Provider) do
        provides :first
        define_method(:boot) { booted << :first }
      end
      Class.new(Legion::Provider) do
        provides :second
        depends_on :first
        define_method(:boot) { booted << :second }
      end

      instances = described_class.boot!(mode: :full, timeout: 5)
      expect(booted).to eq(%i[first second])
      expect(instances.length).to eq(2)
    end
  end

  describe '.shutdown!' do
    it 'shuts down instances in reverse boot order' do
      shut = []

      Class.new(Legion::Provider) do
        provides :a_prov
        define_method(:boot) { nil }
        define_method(:shutdown) { shut << :a_prov }
      end
      Class.new(Legion::Provider) do
        provides :b_prov
        depends_on :a_prov
        define_method(:boot) { nil }
        define_method(:shutdown) { shut << :b_prov }
      end

      instances = described_class.boot!(mode: :full, timeout: 5)
      described_class.shutdown!(instances)
      expect(shut).to eq(%i[b_prov a_prov])
    end

    it 'does not raise if a shutdown fails' do
      Class.new(Legion::Provider) do
        provides :fragile
        define_method(:boot) { nil }
        define_method(:shutdown) { raise 'boom' }
      end

      instances = described_class.boot!(mode: :full, timeout: 5)
      expect { described_class.shutdown!(instances) }.not_to raise_error
    end
  end

  describe '.reset!' do
    it 'clears all registered providers' do
      Class.new(Legion::Provider) { provides :temp }
      described_class.reset!
      expect(described_class.providers).to be_empty
    end
  end

  describe 'selected module owners' do
    def owner_module(events:, name:, ready: true, **)
      Module.new do
        define_singleton_method(:boot) { |mode:, **| events << [name, :boot, mode] }
        define_singleton_method(:ready?) { |**| ready }
        define_singleton_method(:after_extensions) { |**| events << [name, :after_extensions] }
        define_singleton_method(:prepare_shutdown) { |**| events << [name, :prepare_shutdown] }
        define_singleton_method(:after_extensions_shutdown) { |**| events << [name, :after_extensions_shutdown] }
        define_singleton_method(:shutdown) { events << [name, :shutdown] }
      end
    end

    it 'keeps module registration dormant and boots only selected actual owners and dependencies' do
      events = []
      storage = owner_module(events: events, name: :storage)
      application = owner_module(events: events, name: :application)
      described_class.register_module(name: :application, owner: application, depends_on: [:storage])
      described_class.register_module(name: :storage, owner: storage)
      described_class.register_module(name: :application, owner: application, depends_on: [:storage])
      expect(described_class.boot!).to eq([])
      expect(events).to be_empty
      expect(described_class.boot!(selected: [:application], mode: :lite)).to eq([storage, application])
      expect(events).to eq([%i[storage boot lite], %i[application boot lite]])

      expect { described_class.register_module(name: :storage, owner: Module.new) }
        .to raise_error(Legion::Provider::RegistrationConflictError)
    end

    it 'validates missing selections and cycles before booting any module' do
      events = []
      owner = owner_module(events: events, name: :first)
      expect { described_class.boot!(selected: [:missing]) }.to raise_error(Legion::Provider::MissingDependencyError)
      described_class.register_module(name: :first, owner: owner, depends_on: [:missing])
      expect { described_class.boot!(selected: [:first]) }.to raise_error(Legion::Provider::MissingDependencyError)
      described_class.register_module(name: :missing, owner: owner_module(events: events, name: :missing), depends_on: [:first])
      expect { described_class.boot!(selected: [:first]) }.to raise_error(Legion::Provider::CyclicDependencyError)
      expect(events).to be_empty
    end

    it 'uses actual owners for lifecycle hooks and retains dependencies during a pending shutdown retry' do
      events = []
      storage = owner_module(events: events, name: :storage)
      application = owner_module(events: events, name: :application)
      described_class.register_module(name: :storage, owner: storage)
      described_class.register_module(name: :application, owner: application, depends_on: [:storage])
      owners = described_class.boot!(selected: [:application])
      expect(described_class.after_extensions!(instances: owners)).to be true
      expect(described_class.prepare_shutdown!(instances: owners)).to be true
      expect(described_class.after_extensions_shutdown!(instances: owners)).to be true
      expect(events.last(4)).to eq([%i[application prepare_shutdown], %i[storage prepare_shutdown],
                                    %i[application after_extensions_shutdown], %i[storage after_extensions_shutdown]])

      allow(application).to receive(:shutdown).and_return(false, { stopped: false, quiescing: true }, true)
      expect(storage).to receive(:shutdown).once.and_call_original
      expect(described_class.shutdown!(owners)).to be false
      expect(Legion::Readiness.status[:storage]).to be true
      expect(described_class.shutdown!(owners)).to be false
      expect(Legion::Readiness.status[:storage]).to be true
      expect(described_class.shutdown!(owners)).to equal(owners)
      expect(described_class.shutdown!(owners)).to equal(owners)
      expect(Legion::Readiness.status[:storage]).to be false
    end

    it 'cleans up a partially booted selection in reverse order without swallowing the original failure' do
      events = []
      storage = owner_module(events: events, name: :storage)
      application = owner_module(events: events, name: :application, ready: false)
      described_class.register_module(name: :storage, owner: storage)
      described_class.register_module(name: :application, owner: application, depends_on: [:storage])
      expect { described_class.boot!(selected: [:application]) }.to raise_error(Legion::Provider::MissingDependencyError, /not ready/)
      expect(events.last(2)).to eq([%i[application shutdown], %i[storage shutdown]])
    end

    it 'finishes a pending failed-boot rollback before another boot can start' do
      events = []
      storage = owner_module(events: events, name: :storage)
      application = owner_module(events: events, name: :application, ready: false)
      described_class.register_module(name: :storage, owner: storage)
      described_class.register_module(name: :application, owner: application, depends_on: [:storage])
      allow(application).to receive(:shutdown).and_return(false, false, true)
      expect { described_class.boot!(selected: [:application]) }.to raise_error(Legion::Provider::MissingDependencyError, /not ready/)
      expect(described_class.pending_rollback).to eq([storage, application])
      expect { described_class.boot!(selected: [:application]) }.to raise_error(Legion::Provider::MissingDependencyError, /rollback/)
      expect(events.count { |row| row[1] == :boot }).to eq(2)
      expect(events).not_to include(%i[storage shutdown])

      allow(application).to receive(:ready?).and_return(true)
      expect(described_class.boot!(selected: [:application])).to eq([storage, application])
      expect(described_class.pending_rollback).to eq([])
      expect(events.count { |row| row[1] == :boot }).to eq(4)
      expect(events).to include(%i[storage shutdown])
    end
  end
end
