# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Extensions::Actors::Subscription, 'subscription bindings' do
  it 'declares the extension dead-letter exchange, queue and binding on the receiver even during a temporary build' do
    owner = stub_const('Legion::Extensions::Orchard', Module.new)
    transport = stub_const("#{owner.name}::Transport", Module.new { extend Legion::Extensions::Transport })
    stub_const("#{transport.name}::Queues", Module.new)
    stub_const("#{transport.name}::Exchanges", Module.new)
    dlx = stub_const("#{transport.name}::Exchanges::Dlx", Class.new(Legion::Transport::Exchange))
    exchange = Class.new(Legion::Transport::Exchange)
    receiver = double('declaration owner')
    queue = double('dead-letter queue')
    allow(transport).to receive_messages(transport_class: transport, default_exchange: exchange)
    expect(Legion::Transport::Connection).to receive(:with_binding_channel).twice.with(no_args).and_yield(receiver)
    expect(dlx).to receive(:new).with(channel: receiver)
    expect(exchange).to receive(:new).with(channel: receiver).and_return(double(exchange_name: 'orchard'))
    expect(Legion::Transport::Queue).to receive(:new).with('orchard.dlx', auto_delete: false, channel: receiver).and_return(queue)
    expect(queue).to receive(:bind).with('orchard.dlx', routing_key: '#').and_return(queue)

    transport.auto_create_dlx_exchange
    transport.auto_create_dlx_queue
    expect(transport.default_exchange_name).to eq('orchard')
  end

  it 'passes the receiving channel to both ends of a direct build' do
    receiver = double('declaration owner')
    source = Class.new(Legion::Transport::Exchange)
    target = Class.new(Legion::Transport::Queue)
    sender = double('exchange')
    queue = double('queue')
    topology = Module.new { extend Legion::Extensions::Transport }
    allow(topology).to receive(:log).and_return(double(debug: nil))
    expect(Legion::Transport::Connection).to receive(:with_binding_channel).with(building: true).and_yield(receiver)
    expect(source).to receive(:new).with(channel: receiver).and_return(sender)
    expect(target).to receive(:new).with(channel: receiver).and_return(queue)
    expect(queue).to receive(:bind).with(sender, routing_key: 'work').and_return(queue)
    topology.build_e_to_q([{ from: source, to: target, routing_key: 'work' }])
  end

  it 'restores only the declared and generated routes of eligible actors after a restart' do
    # Connector selection happens when the host loads. Keep the classes alive
    # across fresh Lite sessions in one isolated Ruby process.
    code = <<~RUBY
      require 'legion'
      require 'legion/extensions/transport'
      raise 'expected Lite transport' unless Legion::Transport::Connection.lite_mode?
      Legion::Settings.load(config_dir: Dir.pwd)

      module Legion::Extensions::ReloadProbe
        module Transport
          extend Legion::Extensions::Transport

          class << self
            attr_accessor :key, :broken, :hooks

            def require_transport_items; end

            def e_to_q
              self.hooks = hooks.to_i + 1
              [{ to: 'declared', routing_key: key }]
            end

            def additional_e_to_q
              raise IOError, 'incomplete topology' if broken

              [{ to: 'declared', routing_key: key }, { to: 'declared', routing_key: 'work.alias' }]
            end
          end

          module Exchanges; end
          module Queues
            class Declared < Legion::Transport::Queue
              class << self
                attr_accessor :passive
                def keys = @keys ||= []
              end

              def queue_options = { passive: self.class.passive == true }

              def bind(exchange, options = {})
                self.class.keys << options.fetch(:routing_key)
                super
              end
            end
          end
        end

        module Runners
          module Receipt
            def self.events = @events ||= []
            def self.record(id:, **) = events << id
          end

          module Declared
            def self.events = @events ||= []
            def self.record(**) = events << true
          end
        end

        module Actor
          class Receipt < Legion::Extensions::Actors::Subscription
            use_runner false
          end
          class Declared < Legion::Extensions::Actors::Subscription
            use_runner false
          end
        end
      end

      probe = Legion::Extensions::ReloadProbe
      3.times do |generation|
        Legion::Service.allocate.send(:setup_transport)
        local = probe::Actor::Receipt.new(local_registration: true)
        raise 'local registration opened a queue' if local.instance_variable_defined?(:@queue)
        receipt = probe::Actor::Receipt.new
        declared = probe::Actor::Declared.new
        if generation == 1
          receipt.prepare
          receipt.activate
        else
          receipt.subscribe
        end
        declared.subscribe
        exchange = probe::Transport::Exchanges::ReloadProbe.new
        body = Legion::JSON.dump({ function: 'record', id: generation })
        exchange.publish(body, routing_key: 'lex.reload_probe.runners.receipt.record', content_type: 'application/json')
        result = exchange.publish(body, routing_key: 'lex.reload_probe.runners.declared.record', content_type: 'application/json')
        raise 'declared queue received a generated route' if result[:routed]
        raise 'missing or duplicate delivery' unless probe::Runners::Receipt.events == (0..generation).to_a
        receipt.cancel
        declared.cancel
      ensure
        Legion::Transport::Connection.shutdown
      end

      def restart
        Legion::Transport::Connection.shutdown if Legion::Transport::Connection.session_open?
        Legion::Service.allocate.send(:setup_transport)
      end

      def routed?(key)
        source = Legion::Extensions::ReloadProbe::Transport.default_exchange.new
        source.publish(Legion::JSON.dump({ function: 'record' }), routing_key: key, content_type: 'application/json')[:routed]
      end

      def rejected
        yield
        raise 'obsolete subscription was accepted'
      rescue IOError => e
        raise unless e.message.include?('subscription topology')
      end

      transport = probe::Transport
      actor = probe::Actor::Declared
      queue = transport::Queues::Declared
      restart
      transport.key = 'work.primary'
      transport.build
      raise 'missing initial route' unless routed?('work.primary')

      restart
      queue.keys.clear
      actor.new(local_registration: true)
      receiver = actor.new
      receiver.prepare
      raise 'bound before activation' if routed?('work.primary')
      cached = Legion::Transport::Exchange.instance_cache.value.dup
      2.times { receiver.activate }
      raise 'consumer exchange retained in publisher cache' unless cached == Legion::Transport::Exchange.instance_cache.value
      raise 'bindings changed' unless queue.keys == %w[work.primary work.alias]
      raise 'builder hook repeated' unless transport.hooks == 1
      raise 'missing declared route' unless routed?('work.primary') && routed?('work.alias')
      raise 'duplicate delivery' unless probe::Runners::Declared.events.size == 2
      receiver.cancel
      receiver.activate
      raise 'cancelled subscriber revived' unless routed?('work.primary') && probe::Runners::Declared.events.size == 2

      restart
      receiver = actor.new
      queue.passive = true
      receiver.prepare
      queue.passive = false
      receiver.activate
      raise 'queue prepared passively was rebound' if routed?('work.primary')
      receiver.cancel

      receiver = actor.new
      receiver.prepare
      queue.passive = true
      receiver.activate
      raise 'passive queue rebound' if routed?('work.primary')
      receiver.cancel
      queue.passive = false

      stale = actor.new
      stale.prepare
      stale.instance_variable_get(:@queue).channel.close
      transport.key = 'work.replaced'
      transport.build
      rejected { stale.activate }
      stale.cancel
      raise 'late activation restored the old route' if routed?('work.primary')

      transport.broken = true
      transport.build
      restart
      rejected { actor.new.prepare }
      raise 'partial topology leaked' if routed?('work.replaced')
      transport.broken = false

      Legion::Settings.with_overlay(transport: { tenant_topology: { enabled: true } }) do
        Legion::Transport::TenantTopology.define_singleton_method(:current_tenant_id) { Thread.current[:test_tenant] }
        Thread.current[:test_tenant] = 'first'
        transport.build
        restart
        Thread.current[:test_tenant] = 'other'
        foreign = actor.new
        foreign.prepare
        foreign.activate
        raise 'route copied into a different tenant' if routed?('work.replaced')
        foreign.cancel
        Thread.current[:test_tenant] = 'first'
        receiver = actor.new
        receiver.prepare
        receiver.activate
        raise 'missing owned route' unless routed?('work.replaced')
        raise 'wrong delivery count after reload' unless probe::Runners::Declared.events.size == 3
        receiver.cancel
      end
      Legion::Transport::Connection.shutdown
    RUBY

    Dir.mktmpdir('subscription-reload') do |dir|
      env = { 'HOME' => dir, 'TMPDIR' => dir, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite',
              'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s, 'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s,
              'BUNDLE_FROZEN' => 'true', 'BUNDLE_IGNORE_CONFIG' => 'true', 'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin", 'LANG' => 'en_US.UTF-8' }
      path = Bundler.settings.path
      env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
      _out, err, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', code, chdir: dir, unsetenv_others: true)
      expect(status).to be_success, err
    end
  end
end
