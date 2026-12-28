# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe 'Legion service loading' do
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
