# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe 'Legion service loading' do
  it 'initializes Host defaults without parsing project configuration until the native settings stage' do
    source = <<~RUBY
      baseline = ARGV.fetch(0) == 'selected-baseline'
      namespaces = %i[extensions transport fleet]
      if baseline
        require 'legion/gaia/settings'
        require 'legion/mcp/settings'
        require 'legion/fleet/settings'
        baseline_schemas = namespaces.to_h { |key| [key, Legion::Settings.schema.schema_for(key)] }
      end
      require 'legion/service/settings'
      settings = Legion::Settings
      raise 'project cache was parsed during Host import' if settings[:cache][:server] == 'cache.fixture.invalid:11211'
      raise 'Host defaults missing' unless settings[:extensions][:shutdown_timeout] == 15 && settings[:transport][:task_update_attempts] == 3
      schemas = baseline ? baseline_schemas : namespaces.to_h { |key| [key, settings.schema.schema_for(key)] }
      raise 'MCP runtime started on import' if $LOADED_FEATURES.any? { |path| path.end_with?('/legion/mcp.rb') }
      if !baseline && $LOADED_FEATURES.any? { |path| path.end_with?('/legion/gaia/settings.rb') }
        raise 'GAIA settings loaded on unselected import'
      end
      settings.load(config_dirs: [ENV.fetch('LEGION_SETTINGS_DIRS')])
      raise 'normal project configuration lost' unless settings[:cache][:server] == 'cache.fixture.invalid:11211'
      raise 'configured extension flag lost' unless settings[:extensions][:fixture_extension][:enabled] == false
      raise 'configured transport lost' unless settings[:transport][:subscription_pool_size] == 3
      raise 'configured fleet value lost' unless settings[:fleet][:transport][:retry_base_delay_seconds] == 2
      validation = []
      begin
        settings.validate!
      rescue Legion::Settings::ValidationError => error
        validation = error.errors
      end
      puts Legion::JSON.dump({ validation: validation, schemas: schemas })
    RUBY

    Dir.mktmpdir('legion-core-settings-') do |home|
      File.write(File.join(home, '.legionio.env'), "cache.server=cache.fixture.invalid:11211\n")
      operator = {
        extensions: { fixture_extension: { enabled: false }, blocked: ['lex-fixture'] },
        transport: { subscription_pool_size: 3 }, fleet: { transport: { retry_base_delay_seconds: 2 } }
      }
      File.write(File.join(home, 'operator.json'), Legion::JSON.dump(operator))
      env = { 'HOME' => home, 'TMPDIR' => home, 'LEGION_SETTINGS_DIRS' => home, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite' }
      reports = %w[selected-baseline unselected-candidate].map do |mode|
        output, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', source, mode, chdir: home)
        expect(status).to be_success, error
        Legion::JSON.load(output.lines.last)
      end
      expect(reports.last).to eq(reports.first)
    end
  end

  it 'keeps unselected daemon settings and ordinary execution free of the GAIA settings import' do
    source = <<~RUBY
      require 'legion/settings'
      Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false)
      Kernel.prepend(Module.new do
        def require(path)
          raise LoadError, 'unselected GAIA settings import' if path == 'legion/gaia/settings'
          super
        end
      end)
      require 'legion'
      [{ role: :api }, { role: :router }, { role: :full, gaia: false }].each do |options|
        service = Legion::Service.allocate
        def service.setup_logging(**); end
        def service.apply_cli_overrides(**) = throw(:settings_loaded)
        catch(:settings_loaded) { service.send(:initialize, **options) }
        raise 'owner selection changed' unless service.instance_variable_get(:@gaia_requested) == false
        service.setup_gaia
      end
      raise 'disabled owner loaded' if $LOADED_FEATURES.any? { |path| path.end_with?('/legion/gaia/settings.rb') }
      module HostUnselectedJob
        def self.perform(**) = { success: true }
      end
      outcome = Legion::Runner.run(runner_class: HostUnselectedJob, function: :perform, generate_task: false, check_subtask: false)
      raise 'ordinary task changed' unless outcome[:status] == 'task.completed'
      puts 'disabled-owner-isolated'
    RUBY

    Dir.mktmpdir('legion-unselected-') do |home|
      File.write(File.join(home, '.legionio.env'), '')
      env = { 'HOME' => home, 'TMPDIR' => home, 'LEGION_SETTINGS_DIRS' => home, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite' }
      output, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', source, chdir: home)
      expect(status).to be_success, error
      expect(output.lines.last&.strip).to eq('disabled-owner-isolated')
    end
  end

  it 'retains selected native defaults, operator values, overlays and force reload behavior' do
    source = <<~RUBY
      require 'legion'
      Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false)
      directory = ENV.fetch('LEGION_SETTINGS_DIRS')
      File.write(File.join(directory, 'gaia.json'), Legion::JSON.dump({
        gaia: { enabled: false, learning: { enabled: false }, channels: { cli: { review_wait_timeout: 12.5 } } }
      }))
      service = Legion::Service.allocate
      service.instance_variable_set(:@gaia_requested, true)
      service.setup_settings
      defaults = Legion::Gaia::Settings.default
      verify = lambda do
        config = Legion::Settings[:gaia]
        raise 'explicit false lost' unless config[:enabled] == false && config[:learning][:enabled] == false
        raise 'nested override lost' unless config[:channels][:cli][:review_wait_timeout] == 12.5
        raise 'owner default missing' unless config[:channels][:cli][:review_poll_interval] == defaults[:channels][:cli][:review_poll_interval]
      end
      verify.call
      Legion::Settings.with_overlay(gaia: { learning: { enabled: true }, channels: { cli: { review_poll_interval: nil } } }) do
        service.setup_settings
        config = Legion::Settings[:gaia]
        raise 'overlay lost' unless config[:learning][:enabled] == true && config[:channels][:cli][:review_poll_interval].nil?
      end
      verify.call
      Legion::Settings.load(force: true, config_dirs: [directory])
      service.setup_settings
      verify.call
      puts 'selected-owner-preserved'
    RUBY

    Dir.mktmpdir('legion-selected-') do |home|
      File.write(File.join(home, '.legionio.env'), '')
      env = { 'HOME' => home, 'TMPDIR' => home, 'LEGION_SETTINGS_DIRS' => home, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite' }
      output, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', source, chdir: home)
      expect(status).to be_success, error
      expect(output.lines.last&.strip).to eq('selected-owner-preserved')
    end
  end

  it 'loads the host service even when Settings activated Logging first' do
    source = <<~RUBY
      require 'legion/settings'
      # Reproduce the load path order of a standalone Settings consumer.
      $LOAD_PATH.unshift(*Gem.loaded_specs.fetch('legion-logging').full_require_paths)
      require 'legion'
      expected = File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'lib/legion/service.rb')
      actual = Legion::Service.instance_method(:initialize).source_location.first
      abort unless Legion::Service.is_a?(Class) && File.identical?(expected, actual)
    RUBY

    Dir.mktmpdir('legion-service') do |home|
      env = { 'HOME' => home, 'TMPDIR' => home, 'LEGION_SETTINGS_DIRS' => home, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite' }
      _out, err, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', source, chdir: home)
      expect(status).to be_success, err
    end
  end

  it 'keeps a configured review policy unchanged when MCP loads after workers can start' do
    source = <<~RUBY
      require 'legion'
      configured = {
        syntax_check: true, run_specs: true, llm_review: true, review_k: 1,
        review_models: [{ provider: 'local', instance: 'primary', model: 'review', max_tokens: 65_536, maximum_attempts: 1 }]
      }
      directory = ENV.fetch('LEGION_SETTINGS_DIRS')
      File.write(File.join(directory, 'codegen.json'),
                 Legion::JSON.dump({ codegen: { self_generate: { validation: configured } } }))
      Legion::Service.allocate.setup_settings
      before = Legion::JSON.load(Legion::JSON.dump(Legion::Settings[:codegen][:self_generate][:validation]))

      require 'legion/mcp'
      after = Legion::Settings[:codegen][:self_generate][:validation]
      abort 'MCP changed the admitted review policy' unless before == after
      abort 'startup replaced the configured review route or limits' unless before.slice(*configured.keys) == configured
    RUBY

    Dir.mktmpdir('legion-review-settings') do |home|
      env = { 'HOME' => home, 'TMPDIR' => home, 'LEGION_SETTINGS_DIRS' => home, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite',
              'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s, 'BUNDLE_FROZEN' => 'true', 'BUNDLE_IGNORE_CONFIG' => 'true',
              'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin", 'LANG' => 'en_US.UTF-8' }
      path = Bundler.settings.path
      env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
      _out, err, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', source, chdir: home, unsetenv_others: true)
      expect(status).to be_success, err
    end
  end
end
