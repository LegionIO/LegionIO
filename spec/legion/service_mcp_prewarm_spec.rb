# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Service, '#prewarm_mcp' do
  # Loading MCP also loads optional code generation. Exercise the real builder
  # in an isolated process so other API specs retain their original services.
  it 'builds the tool index exactly once through the shared server' do
    code = <<~'RUBY'
      require 'legion'
      require 'legion/mcp'
      builds = 0
      Legion::MCP::Server.define_singleton_method(:populate_embedding_index) { |**| builds += 1 }
      Legion::Service.allocate.prewarm_mcp.value
      abort "expected one index build, observed #{builds}" unless builds == 1
    RUBY
    Dir.mktmpdir('mcp-prewarm') do |dir|
      env = { 'HOME' => dir, 'TMPDIR' => dir, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite',
              'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s, 'BUNDLE_FROZEN' => 'true', 'BUNDLE_IGNORE_CONFIG' => 'true',
              'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin", 'LANG' => 'en_US.UTF-8' }
      path = Bundler.settings.path
      env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
      _stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', code, chdir: dir, unsetenv_others: true)
      expect(status).to be_success, stderr
    end
  end
end
