# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Extensions::Actors::Subscription, 'generated queue bindings' do
  it 'rebinds once after a transport restart without binding declared or local-only queues' do
    # Connector selection happens when the host loads. Keep the classes alive
    # across fresh Lite sessions in one isolated Ruby process.
    code = <<~RUBY
      require 'legion'
      raise 'expected Lite transport' unless Legion::Transport::Connection.lite_mode?
      Legion::Settings.load(config_dir: Dir.pwd)

      module Legion::Extensions::ReloadProbe
        module Transport
          module Exchanges; end
          module Queues
            class Declared < Legion::Transport::Queue; end
          end
        end

        module Runners
          module Receipt
            def self.events = @events ||= []
            def self.record(id:, **) = events << id
          end

          module Declared
            def self.record(**) = raise('unexpected generic delivery')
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
