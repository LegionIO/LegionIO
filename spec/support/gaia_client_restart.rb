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
        raise 'Training did not finish' unless trained.fetch(:learned) == 8

        # Start a clean VM with only the installation directory carried over.
        results[order] = worker(home: home, agent: agent, phase: 'review', order: order).fetch(:choices)
      end
    end
    Dir.mktmpdir('review-', root) do |home|
      results[:interpreted] = worker(home: home, agent: 'three', phase: 'interpret', order: :original).fetch(:interpreted)
    end
    Dir.mktmpdir('review-', root) do |home|
      results[:loopback] = worker(home: home, agent: 'loopback', phase: 'loopback', order: :original).fetch(:loopback)
    end
    raise 'Choices did not follow history' unless results[:original].uniq.size == 2 && results[:swapped] == results[:original].reverse
    raise 'Instance name changed the choice' unless results[:replica] == results[:original]

    results
  end

  def self.worker(home:, agent:, phase:, order:, **)
    env = {
      'HOME' => home, 'TMPDIR' => home, 'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
      'BUNDLE_GEMFILE' => Bundler.default_gemfile.expand_path.to_s,
      'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s,
      'BUNDLE_FROZEN' => 'true', 'BUNDLE_IGNORE_CONFIG' => 'true', 'LEGION_DNS_BOOTSTRAP' => 'false',
      'LEGION_MODE' => 'lite', 'RACK_ENV' => 'test', 'LANG' => 'en_US.UTF-8'
    }
    path = Bundler.settings.path
    env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
    script = File.expand_path('gaia_client_restart/worker.rb', __dir__)
    out, err, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', script, agent, phase, order.to_s, chdir: home, unsetenv_others: true)
    unless status.success?
      location = err.lines.filter_map { |line| line[%r{gaia_client_restart/\w+\.rb:\d+}] }.first
      raise "#{phase} failed for #{order} (#{status.exitstatus}) at #{location}"
    end

    line = out.lines.find { |row| row.start_with?('ACCEPTED ') }
    raise "No result from #{phase}" unless line

    Legion::JSON.load(line.delete_prefix('ACCEPTED '))
  end
  private_class_method :worker
end

$stdout.write("#{Legion::JSON.dump(GaiaClientRestart.run)}\n") if $PROGRAM_NAME == __FILE__
