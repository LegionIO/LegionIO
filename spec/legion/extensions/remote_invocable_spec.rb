# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions do
  describe 'generated subscriptions for nested extensions' do
    let(:parent) { stub_const('Legion::Extensions::NestedPolicy', Module.new { extend Legion::Extensions::Core }) }

    before do
      allow(parent).to receive(:extension_path).and_return('/lex-nested-policy/lib/legion/extensions/nested_policy')
    end

    def build_child(parent:, name: :Worker, remote: nil, explicit: false, path: nil)
      child = stub_const("#{parent.name}::#{name}", Module.new)
      child.extend(Legion::Extensions::Core) if explicit
      child.define_singleton_method(:remote_invocable?) { remote } unless remote.nil?
      stub_const("#{child.name}::Runners", Module.new)
      stub_const("#{child.name}::Runners::Compute", Module.new do
        def compute(**)
          { success: true }
        end
      end)
      stub_const("#{child.name}::Actor", Module.new)
      stub_const("#{child.name}::Actor::Refresh", Class.new(Legion::Extensions::Actors::Every))

      described_class.send(:inject_core_into_subextension!, parent, child, name)
      allow(child).to receive(:extension_path).and_return(path || "#{parent.extension_path}/#{name.downcase}")
      allow(child).to receive(:runner_files).and_return(['runners/compute.rb'])
      allow(child).to receive(:actor_files).and_return(['actors/refresh.rb'])
      allow(child).to receive(:require_files)
      allow(child).to receive(:settings).and_return({})
      child.build_runners
      child.build_actors
      child
    end

    it 'retains nested runners and timers under a local parent without generating subscriptions' do
      allow(parent).to receive(:remote_invocable?).and_return(false)
      child = build_child(parent: parent)
      leaf = build_child(parent: child, name: :Detail)

      [child, leaf].each do |owner|
        expect(owner.remote_invocable?).to be(false)
        expect(owner.runner_modules.first.compute).to eq(success: true)
        expect(owner.actors.keys).to eq([:refresh])
        expect(owner.actors[:refresh][:actor_class]).to be < Legion::Extensions::Actors::Every
        expect(owner.const_get(:Actor, false).const_defined?(:Compute, false)).to be(false)
      end
    end

    it 'keeps the default subscription for a remote parent' do
      child = build_child(parent: parent)
      expect(child.actors.fetch(:compute)[:actor_class]).to be < Legion::Extensions::Actors::Subscription
    end

    it 'applies the same local default when the child already extends Core' do
      allow(parent).to receive(:remote_invocable?).and_return(false)
      expect(build_child(parent: parent, explicit: true).actors.keys).to eq([:refresh])
    end

    it 'keeps the default for a separate gem sharing the parent namespace' do
      allow(parent).to receive(:remote_invocable?).and_return(false)
      child = build_child(parent: parent, path: '/lex-nested-policy-worker/lib/legion/extensions/nested_policy/worker')
      expect(child.actors.fetch(:compute)[:type]).to eq('meta')
    end

    it 'respects a child that opts out under a remote parent' do
      expect(build_child(parent: parent, remote: false).actors.keys).to eq([:refresh])
    end

    it 'respects a child that explicitly opts in under a local parent' do
      allow(parent).to receive(:remote_invocable?).and_return(false)
      expect(build_child(parent: parent, remote: true).actors.fetch(:compute)[:type]).to eq('meta')
    end
  end

  describe '.resolve_remote_invocable' do
    before do
      allow(Legion::Settings).to receive(:dig).with(:extensions, anything).and_return(nil)
    end

    context 'level 5: default' do
      it 'returns true when nothing is configured' do
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext)).to be true
      end
    end

    context 'level 4: extension module method' do
      it 'returns false when extension declares remote_invocable? false' do
        ext = Module.new { def self.remote_invocable? = false }
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, extension: ext)).to be false
      end

      it 'returns true when extension declares remote_invocable? true' do
        ext = Module.new { def self.remote_invocable? = true }
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, extension: ext)).to be true
      end
    end

    context 'level 3: runner class method' do
      it 'returns false when runner class declares remote_invocable? false' do
        runner = Module.new { def self.remote_invocable? = false }
        ext = Module.new { def self.remote_invocable? = true }
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, runner_class: runner, extension: ext)).to be false
      end

      it 'does not use remote_invocable? inherited from a superclass singleton chain' do
        parent = Class.new { def self.remote_invocable? = false }
        child = Class.new(parent)
        # child inherits remote_invocable? from parent but does not define it directly
        ext = Module.new { def self.remote_invocable? = true }
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, runner_class: child, extension: ext)).to be true
      end

      it 'honors remote_invocable? defined via extend' do
        mod = Module.new { def remote_invocable? = false }
        runner = Module.new { extend mod }
        # runner has remote_invocable? via extend — should be used at level 3
        ext = Module.new { def self.remote_invocable? = true }
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, runner_class: runner, extension: ext)).to be false
      end

      it 'runner class method overrides extension module method' do
        runner = Module.new { def self.remote_invocable? = false }
        ext = Module.new { def self.remote_invocable? = true }
        result = described_class.resolve_remote_invocable(extension_name: :test_ext, runner_class: runner, extension: ext)
        expect(result).to be false
      end
    end

    context 'level 2: extension settings' do
      before do
        allow(Legion::Settings).to receive(:dig).with(:extensions, :test_ext).and_return({ remote_invocable: false })
      end

      it 'returns false from settings' do
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext)).to be false
      end

      it 'extension settings override extension module method' do
        ext = Module.new { def self.remote_invocable? = true }
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, extension: ext)).to be false
      end
    end

    context 'level 1: per-runner settings (runner-specific override)' do
      before do
        allow(Legion::Settings).to receive(:dig).with(:extensions, :test_ext).and_return({
                                                                                           runners: { my_runner: { remote_invocable: false } }
                                                                                         })
      end

      it 'returns false for the specific runner configured' do
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, actor_name: :my_runner)).to be false
      end

      it 'falls through to lower levels for unconfigured runners' do
        # No extension-level setting, no runner class, no extension module — falls to default true
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, actor_name: :other_runner)).to be true
      end

      it 'per-runner settings override extension module method' do
        ext = Module.new { def self.remote_invocable? = true }
        expect(described_class.resolve_remote_invocable(extension_name: :test_ext, actor_name: :my_runner, extension: ext)).to be false
      end
    end
  end

  describe '@local_tasks' do
    it 'is accessible via attr_reader' do
      expect(described_class).to respond_to(:local_tasks)
    end

    it 'is initialized as an array after hook_extensions' do
      described_class.instance_variable_set(:@local_tasks, [])
      expect(described_class.local_tasks).to be_an(Array)
    end
  end

  describe '.hook_subscription_actors_pooled' do
    let(:disabled_extension) { Module.new { def self.remote_invocable? = false } }
    let(:enabled_extension) { Module.new { def self.remote_invocable? = true } }

    around do |example|
      Legion::Settings.with_overlay(transport: Legion::Service::Settings.transport) { example.run }
    end

    def actor_hash(extension:)
      { extension_name: :test_ext, actor_name: 'test_sub', settings_path: nil,
        actor_class: Class.new, extension: extension }
    end

    before do
      allow(Legion::Settings).to receive(:dig).and_return(nil)
      Legion::Extensions.instance_variable_set(:@local_tasks, Concurrent::Array.new)
      Legion::Extensions.instance_variable_set(:@subscription_tasks, Concurrent::Array.new)
      Legion::Extensions.instance_variable_set(:@running_instances, Concurrent::Array.new)
    end

    after do
      pool = Legion::Extensions.instance_variable_get(:@subscription_pool)
      pool&.shutdown
      pool&.wait_for_termination(5)
    end

    it 'routes a non-remotely-invocable actor to local tasks' do
      hash = actor_hash(extension: disabled_extension)

      expect { described_class.send(:hook_subscription_actors_pooled, [hash]) }.not_to raise_error
      expect(Legion::Extensions.instance_variable_get(:@local_tasks)).to include(hash)
      expect(Legion::Extensions.instance_variable_get(:@subscription_tasks)).to be_empty
    end

    it 'spawns and activates a remotely-invocable actor on the pool' do
      spawned = []
      activated = []
      actor_class = Class.new do
        define_method(:initialize) { spawned << self }
        define_method(:activate) { activated << self }
      end
      hash = actor_hash(extension: enabled_extension).merge(actor_class: actor_class)

      expect { described_class.send(:hook_subscription_actors_pooled, [hash]) }.not_to raise_error
      expect(spawned.size).to eq(1)
      expect(activated).to eq(spawned)
      expect(Legion::Extensions.instance_variable_get(:@running_instances)).to include(spawned.first)
    end

    it 'surfaces a programming error and cancels the other consumers from this batch' do
      allow(described_class).to receive(:handle_exception)
      ready = double('ready', prepare: true, activate: true, cancel: true)
      other = actor_hash(extension: enabled_extension).merge(actor_class: double('other actor', new: ready))
      actor_class = Class.new do
        def prepare = raise NoMethodError, 'broken prepare'
      end
      hash = actor_hash(extension: enabled_extension).merge(actor_class: actor_class)

      expect { described_class.send(:hook_subscription_actors_pooled, [other, hash]) }.to raise_error(NoMethodError, 'broken prepare')
      expect(described_class).to have_received(:handle_exception).with(an_instance_of(NoMethodError), level: :error, handled: false,
                                                                                                  operation: :prepare_subscription, extension: :test_ext)
      expect(ready).to have_received(:cancel)
      expect(described_class.instance_variable_get(:@running_instances)).to be_empty
    end

    it 'applies the configured pool size and cancels prepared consumers on timeout' do
      worker = double('subscription', prepare: true, activate: true, cancel: true)
      hash = actor_hash(extension: enabled_extension).merge(actor_class: double('actor class', new: worker))
      pool = double('pool', shutdown: true, kill: true)
      allow(pool).to receive(:post).and_yield
      allow(pool).to receive(:wait_for_termination).and_return(false)
      expect(Concurrent::FixedThreadPool).to receive(:new).with(1).and_return(pool)

      Legion::Settings.with_overlay(transport: { subscription_pool_size: 1, subscription_prepare_timeout: 0.25 }) do
        expect { described_class.send(:hook_subscription_actors_pooled, [hash, hash.dup]) }.to raise_error(Timeout::Error)
      end
      expect(pool).to have_received(:wait_for_termination).with(0.25)
      expect(pool).to have_received(:kill)
      expect(worker).not_to have_received(:activate)
      expect(worker).to have_received(:cancel).twice
      expect(described_class.instance_variable_get(:@running_instances)).to be_empty
    end

    it 'reports the original activation error and releases the prepared channel' do
      actor = double('subscription', prepare: true, cancel: true)
      allow(actor).to receive(:activate).and_raise(IOError, 'connection closed')
      hash = actor_hash(extension: enabled_extension).merge(actor_class: double('actor class', new: actor))
      allow(described_class).to receive(:handle_exception)

      described_class.send(:hook_subscription_actors_pooled, [hash])
      expect(described_class).to have_received(:handle_exception).with(an_instance_of(IOError), level: :error, operation: :activate_subscription,
extension: :test_ext)
      expect(actor).to have_received(:cancel)
      expect(described_class.instance_variable_get(:@running_instances)).to be_empty
    end
  end
end
