# frozen_string_literal: true

# From the LegionIO checkout, bundle exec ruby spec/support/gaia_client_restart.rb
require 'bundler'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'legion/json'
require 'legion/logging/helper'

module GaiaClientRestart
  extend Legion::Logging::Helper

  def self.run(**)
    root = File.expand_path('../../tmp', __dir__)
    FileUtils.mkdir_p(root)
    results = {}
    { original: 'one', swapped: 'one', replica: 'two' }.each do |order, agent|
      Dir.mktmpdir('review-', root) do |home|
        trained = worker(home: home, agent: agent, phase: 'learn', order: order)
        raise 'Training did not finish' unless trained.fetch(:learned) == 12

        # Start a clean VM with only the installation directory carried over.
        results[order] = worker(home: home, agent: agent, phase: 'review', order: order).fetch(:choices)
        results[:corrected] = worker(home: home, agent: agent, phase: 'corrected', order: order) if order == :original
      end
    end
    Dir.mktmpdir('review-', root) do |home|
      results[:interpreted] = worker(home: home, agent: 'three', phase: 'interpret', order: :original).fetch(:interpreted)
    end
    Dir.mktmpdir('review-', root) do |home|
      results[:loopback] = worker(home: home, agent: 'loopback', phase: 'loopback', order: :original).fetch(:loopback)
    end
    Dir.mktmpdir('review-', root) do |home|
      results[:coldstart] = worker(home: home, agent: 'orchard', phase: 'arrival', order: :original)
      results[:graduation] = worker(home: home, agent: 'orchard', phase: 'return', order: :original)
      results[:after_removal] = worker(home: home, agent: 'orchard', phase: 'forget', order: :original)
    end
    results[:shared] = shared_pair(root: root)
    raise 'Choices did not follow history' unless results[:original].uniq.size == 2 && results[:swapped] == results[:original].reverse
    raise 'Instance name changed the choice' unless results[:replica] == results[:original]

    results
  end

  # Keep the dialogue experiment independent of the measured release histories.
  def self.dialogue(**)
    root = File.expand_path('../../tmp', __dir__)
    FileUtils.mkdir_p(root)
    Dir.mktmpdir('review-', root) do |home|
      options = { home: home, agent: 'dialogue', order: :original }
      worker(**options, phase: 'recommend')
      worker(**options, phase: 'recall').fetch(:checks)
    end
  end

  # Only the initial recommendation varies. Both fresh probes receive the
  # same agent, person, thread and request IDs, with no scenario selector.
  def self.inquiries(**)
    root = File.expand_path('../../tmp', __dir__)
    FileUtils.mkdir_p(root)
    2.times.map do |index|
      Dir.mktmpdir('review-', root) do |home|
        worker(home: home, agent: 'inquiry', phase: 'questions', order: index)
        worker(home: home, agent: 'inquiry', phase: 'forecast', order: :probe).fetch(:check)
      end
    end
  end

  # The two agents share one fully migrated backend. Their Data Local,
  # Apollo, signing keys, case permissions and relationships stay separate.
  def self.shared_pair(root:)
    Dir.mktmpdir('review-', root) do |shared|
      worker(home: shared, agent: 'schema', phase: 'schema', order: :setup)
      pair = { stale_contract: 'first', stale_sample: 'second' }
      homes = pair.transform_values { Dir.mktmpdir('review-', shared) }
      results = {}
      %w[intent measure apply withdrawn].each do |phase|
        pair.each do |order, agent|
          results[order] ||= {}
          results[order][phase.to_sym] = worker(home: homes.fetch(order), agent: agent, phase: phase, order: order)
        end
      end
      # Repeat the same observed histories on clean installations with the
      # same agent ID. Only the evidence available at restart changes.
      pair.each_key do |order|
        Dir.mktmpdir('review-', shared) do |home|
          trained = worker(home: home, agent: 'matched', phase: 'learn', order: :original)
          raise 'Incomplete matched history' unless trained.fetch(:learned) == 12

          results[order][:observed] = worker(home: home, agent: 'matched', phase: 'observed', order: order)
        end
      end
      results
    end
  end
  private_class_method :shared_pair

  def self.worker(home:, agent:, phase:, order:, **)
    env = {
      'HOME' => home, 'TMPDIR' => home, 'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
      'BUNDLE_GEMFILE' => Bundler.default_gemfile.expand_path.to_s,
      'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s,
      'BUNDLE_FROZEN' => ENV.fetch('BUNDLE_FROZEN', nil), 'BUNDLE_IGNORE_CONFIG' => 'true', 'LEGION_DNS_BOOTSTRAP' => 'false',
      'LEGION_MODE' => phase == 'schema' ? 'infra' : 'lite', 'RACK_ENV' => 'test', 'LANG' => 'en_US.UTF-8'
    }
    path = Bundler.settings.path
    env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
    script = File.expand_path('gaia_client_restart/worker.rb', __dir__)
    out, err, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', script, agent, phase, order.to_s, chdir: home, unsetenv_others: true)
    unless status.success?
      location = err.lines.filter_map { |line| line[%r{gaia_client_restart/\w+\.rb:\d+}] }.first
      source = err[/[\w-]+\.rb:\d+:in [^\n]*\(([\w:]+)\)$/]
      detail = source && [source.split(':in').first, source[/\(([\w:]+)\)$/, 1]].join(' ')
      count = err[/dispatch count \d+ HTTP \d{3}/]
      raise "#{phase} failed for #{order} (#{status.exitstatus}) at #{location} #{detail} #{count}".strip
    end

    line = out.lines.find { |row| row.start_with?('ACCEPTED ') }
    raise "No result from #{phase}" unless line

    Legion::JSON.load(line.delete_prefix('ACCEPTED '))
  end
  private_class_method :worker
end

$stdout.write("#{Legion::JSON.dump(GaiaClientRestart.run)}\n") if $PROGRAM_NAME == __FILE__
