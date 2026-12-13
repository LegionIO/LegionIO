# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'timeout'

RSpec.describe 'Daemon child lifecycle' do
  it 'boots service workers in the final daemon child and preserves the startup directory' do
    repo_root = File.expand_path('../../..', __dir__)
    Dir.mktmpdir('legion-daemon-lifecycle') do |directory|
      report_path = File.join(directory, 'report.json')
      pid_path = File.join(directory, 'daemon.pid')
      script_path = File.join(directory, 'probe.rb')
      settings_path = File.join(directory, 'settings')
      Dir.mkdir(settings_path)
      File.write(script_path, <<~RUBY)
        require 'legion'
        require 'legion/settings'
        Legion::Settings.loader = Legion::Settings::Loader.new

        class Legion::Service
          def initialize(**)
            @boot_pid = ::Process.pid
            @boot_directory = Dir.pwd
            @stop = Concurrent::Event.new
            ready = Concurrent::Event.new
            @worker = Thread.new do
              ready.set
              @stop.wait
            end
            raise 'service worker did not start' unless ready.wait(5)
          end

          def shutdown
            report = {
              service_pid: @boot_pid,
              shutdown_pid: ::Process.pid,
              worker_alive: @worker.alive?,
              startup_directory: @boot_directory,
              pidfile_pid: File.read(ENV.fetch('LEGION_PROBE_PIDFILE')).to_i
            }
            @stop.set
            @worker.join
            File.write(ENV.fetch('LEGION_PROBE_REPORT'), Legion::JSON.dump(report))
            true
          end
        end

        load ENV.fetch('LEGION_PROBE_EXECUTABLE')
      RUBY
      environment = {
        'HOME'                    => directory,
        'BUNDLE_GEMFILE'          => File.expand_path(ENV.fetch('BUNDLE_GEMFILE', 'Gemfile')),
        'LEGION_SETTINGS_DIRS'    => settings_path,
        'LEGION_PROBE_REPORT'     => report_path,
        'LEGION_PROBE_PIDFILE'    => pid_path,
        'LEGION_PROBE_EXECUTABLE' => File.join(repo_root, 'exe', 'legionio')
      }

      stdout, stderr, status = Timeout.timeout(20) do
        Open3.capture3(environment, RbConfig.ruby, '-I', File.join(repo_root, 'lib'), script_path,
                       'start', '--daemonize', '--pidfile', pid_path, '--time-limit', '0', chdir: directory)
      end
      expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
      report = Legion::JSON.load(File.read(report_path))
      expect(report[:service_pid]).to eq(report[:shutdown_pid])
      expect(report[:worker_alive]).to be true
      expect(report[:pidfile_pid]).to eq(report[:shutdown_pid])
      expect(File.realpath(report[:startup_directory])).to eq(File.realpath(directory))
    ensure
      if pid_path && File.exist?(pid_path)
        begin
          ::Process.kill('TERM', File.read(pid_path).to_i)
        rescue Errno::ESRCH => e
          Legion::Logging.debug("Daemon lifecycle probe already exited: #{e.message}")
        end
      end
    end
  end
end
