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
end
