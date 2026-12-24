# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions do
  describe 'admission before extension or subscriber activation' do
    let(:garden) { stub_const('Legion::Extensions::Garden', Module.new { extend Legion::Extensions::Core }) }
    let(:record) { Concurrent::Array.new }

    around do |example|
      keys = %i[@running_instances @local_tasks @pending_actors @subscription_tasks @subscription_pool @packaged_extension_paths]
      keys.push(:@extensions, :@extension_handle_registry)
      previous = keys.to_h { |key| [key, described_class.instance_variable_get(key)] }
      keys.first(4).each { |key| described_class.instance_variable_set(key, []) }
      described_class.instance_variable_set(:@packaged_extension_paths, Set.new)
      Legion::Settings.with_overlay(transport: { subscription_pool_size: 2, subscription_prepare_timeout: 3 }) { example.run }
    ensure
      previous.each { |key, value| described_class.instance_variable_set(key, value) }
    end

    def subscriber(name:, disabled: false, &prepare)
      trace = record
      klass = Class.new(Legion::Extensions::Actors::Subscription) do
        define_method(:initialize) { trace << [:created, name] }
        define_method(:enabled?) { !disabled }
        define_method(:prepare) do
          trace << [:prepared, name]
          prepare&.call
        end
        define_method(:activate) { trace << [:active, name] }
        define_method(:cancel) { trace << [:cancelled, name] }
      end
      { extension_name: :garden, actor_name: name, extension: garden, settings_path: [:garden, name], actor_class: klass }
    end

    it 'keeps children with their package across a role exclusion and parent reload' do
      paths = Set[garden.name, "#{garden.name}::Separate"]
      described_class.instance_variable_set(:@packaged_extension_paths, paths)
      described_class.instance_variable_set(:@extensions, [{ gem_name: 'lex-garden', const_path: garden.name, settings_path: [:garden] }])
      described_class.instance_variable_set(:@extension_handle_registry, Legion::Extensions::HandleRegistry.new)
      described_class.register_extension_handle('lex-garden', state: :running)
      child = "#{garden.name}::Fresh::Runners::Fruit"
      separate = "#{garden.name}::Separate::Runners::Fruit"

      expect(described_class.dispatch_allowed_for_runner?(child)).to be(true)
      expect(described_class.dispatch_allowed_for_runner?(separate)).to be(false)
      Legion::Settings.with_overlay(extensions: { garden: { fresh: { enabled: false } } }) do
        expect(described_class.dispatch_allowed_for_runner?(child)).to be(false)
      end
      described_class.update_extension_handle('lex-garden', reload_state: :updating)
      expect(described_class.dispatch_allowed_for_runner?(child)).to be(false)
      described_class.register_extension_handle('lex-garden-separate', state: :running)
      expect(described_class.dispatch_allowed_for_runner?(separate)).to be(true)
      expect(described_class.dispatch_allowed_for_runner?('Legion::Extensions::Unpackaged::Runners::Fruit')).to be(true)
    end

    it 'reconciles preloaded and aliased children once and skips disabled or unavailable dependencies' do
      children = %i[Disabled Offline Healthy].to_h do |name|
        child = stub_const("#{garden.name}::#{name}", Module.new { extend Legion::Extensions::Core })
        allow(child).to receive(:autobuild)
        allow(child).to receive(:actors).and_return({})
        allow(child).to receive(:runners).and_return({})
        [name, child]
      end
      stub_const("#{garden.name}::Alias", children[:Healthy])
      allow(children[:Offline]).to receive(:data_required?).and_return(true)
      Legion::Settings.with_overlay(extensions: { garden: { disabled: { enabled: false } } }, data: { connected: false }) do
        described_class.send(:autobuild_submodules, garden, false)
      end
      expect(children[:Disabled]).not_to have_received(:autobuild)
      expect(children[:Offline]).not_to have_received(:autobuild)
      expect(children[:Healthy]).to have_received(:autobuild).once
    end

    it 'never constructs a subscriber under a disabled parent or child, or with a disabled DSL switch' do
      child = subscriber(name: :fruit)
      Legion::Settings.with_overlay(extensions: { garden: { enabled: false } }) do
        described_class.send(:hook_subscription_actors_pooled, [child])
      end
      Legion::Settings.with_overlay(extensions: { garden: { fruit: { enabled: false } } }) do
        described_class.send(:hook_subscription_actors_pooled, [child])
      end
      child[:actor_class].enabled(false)
      described_class.send(:hook_subscription_actors_pooled, [child])
      expect(record).to be_empty
    end

    it 'keeps omitted switches optional and requires boolean true for an explicit switch' do
      actor = subscriber(name: :fruit).merge(settings_path: [:garden])
      expect(described_class.send(:actor_admitted?, actor: actor)).to be(true)

      [true, false, 'false', 'true', 0, nil].each do |value|
        flag = { enabled: value }
        [flag, { actors: { fruit: flag } }, { runners: { fruit: flag } }].each do |entry|
          Legion::Settings.with_overlay(extensions: { garden: entry }) do
            expect(described_class.send(:actor_admitted?, actor: actor)).to be(value == true)
          end
        end
      end
      expect(record).to be_empty
    end

    it 'cancels a disabled instance before prepare and a revoked subscriber before activate' do
      revoked = subscriber(name: :fruit) { revoked[:actor_class].enabled(false) }
      disabled = subscriber(name: :disabled, disabled: true)
      active = subscriber(name: :active)
      described_class.send(:hook_subscription_actors_pooled, [revoked, disabled, active])
      expect(record).to include(%i[cancelled disabled], %i[prepared fruit], %i[cancelled fruit], %i[active active])
      expect(record).not_to include(%i[prepared disabled], %i[active disabled], %i[active fruit])
      expect(described_class.instance_variable_get(:@running_instances).size).to eq(1)
      expect(described_class.instance_variable_get(:@subscription_tasks)).to eq([active])
    end

    it 'deduplicates repeated discovery while retaining explicit worker counts and different owners' do
      actor = subscriber(name: :fruit).merge(size: 2)
      other = actor.merge(extension_name: :other, settings_path: %i[other fruit])
      described_class.instance_variable_set(:@pending_actors, [actor, actor.dup, other])
      described_class.send(:hook_phase_actors, 1)
      expect(record.count(%i[active fruit])).to eq(4)
    end

    it 'does not register a previous phase’s local worker again' do
      allow(garden).to receive(:remote_invocable?).and_return(false)
      actor = subscriber(name: :fruit).merge(runner_class: Module.new)
      described_class.instance_variable_set(:@pending_actors, [actor])
      described_class.send(:hook_phase_actors, 1)
      described_class.instance_variable_set(:@pending_actors, [subscriber(name: :soil).merge(runner_class: Module.new)])
      described_class.send(:hook_phase_actors, 2)
      expect(described_class.instance_variable_get(:@running_instances).count(actor[:actor_class])).to eq(1)
      expect(record).to be_empty
    end

    it 'resolves literal subscription policy from its real owner and runner' do
      stub_const("#{garden.name}::Runners", Module.new)
      runner = stub_const("#{garden.name}::Runners::Fruit", Module.new { def self.remote_invocable? = false })
      stub_const("#{garden.name}::Actor", Module.new)
      stub_const("#{garden.name}::Actor::Fruit", Class.new(Legion::Extensions::Actors::Subscription))
      allow(garden).to receive(:actor_files).and_return(['actors/fruit.rb'])
      allow(garden).to receive(:require_files)
      garden.instance_variable_set(:@runners, { fruit: { runner_module: runner } })
      garden.build_actors
      actor = garden.actors.fetch(:fruit)
      expect(actor).to include(extension: garden, runner_class: runner)
      expect(described_class.resolve_remote_invocable(**actor)).to be(false)
    end
  end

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
