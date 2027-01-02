# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Tools::Discovery, 'bundled extension policy' do
  let(:root) do
    owner = stub_const('Legion::Extensions::CatalogueSample', Module.new)
    owner.extend(Legion::Extensions::Core)
    allow(owner).to receive(:extension_path).and_return('/sample/lib/legion/extensions/catalogue_sample')
    owner
  end

  let(:runner_policy) { Module.new { def mcp_tools? = true } }
  let(:registry) { Legion::Tools::Registry }
  let(:catalogue) { Legion::Settings::Extensions }

  before do
    registry.clear
    allow(Legion::Extensions).to receive(:record_extension_resource)
  end

  after { registry.clear }

  def component(parent:, name:, policy: nil, path: nil, **)
    child = stub_const("#{parent.name}::#{name}", Module.new)
    child.extend(Legion::Extensions::Core)
    child.define_singleton_method(:mcp_tools?) { policy } unless policy.nil?
    stub_const("#{child.name}::Runners", Module.new)
    stub_const("#{child.name}::Runners::Sample", Module.new do
      def inspect_item(**) = { success: true }
    end)
    allow(child).to receive(:extension_path).and_return(path || "#{parent.extension_path}/#{name.downcase}")
    allow(child).to receive(:runner_files).and_return(['runners/sample.rb'])
    allow(child).to receive(:require_files)
    allow(child).to receive(:settings).and_return({})
    child.build_runners
    child
  end

  def discover(*modules)
    allow(Legion::Extensions).to receive(:loaded_extension_modules).and_return(modules)
    described_class.discover_and_register
    registry.all_tools.map(&:tool_name).sort
  end

  it 'honors the same package at every level without disabling the runner' do
    allow(root).to receive(:mcp_tools?).and_return(false)
    child = component(parent: root, name: :Child)
    leaf = component(parent: child, name: :Leaf)
    expect(discover(child, leaf)).to be_empty
    expect(leaf.runner_modules.first.instance_methods(false)).to include(:inspect_item)
    expect(leaf.remote_invocable?).to be(true)
  end

  it 'keeps explicit child and runner opt-ins separate from remote invocation and respects a child opt-out' do
    allow(root).to receive_messages(mcp_tools?: false, remote_invocable?: false)
    child = component(parent: root, name: :Child, policy: true)
    hidden = component(parent: child, name: :Hidden, policy: false)
    reporter = component(parent: root, name: :Report)
    runner = reporter.runner_modules.first
    runner.define_method(:unlisted) { { success: true } }
    runner.extend(runner_policy)
    reporter.build_runners
    expect(discover(reporter)).to be_empty
    runner.definition(:inspect_item, mcp_exposed: true, mcp_prefix: 'public_report')
    expect(discover(child, hidden, reporter)).to eq(%w[legion-catalogue_sample_child-sample-inspect_item public_report])
    expect(catalogue.find_tool('public_report')[:tool_class]).to equal(registry.find('public_report'))

    Legion::Settings.with_overlay(extensions: { catalogue_sample: { enabled: false } }) do
      expect(discover(child, hidden, reporter)).to be_empty
      expect(catalogue.find_tool('public_report')).to be_nil
    end
    expect(child.remote_invocable?).to be(false)
    expect(reporter.remote_invocable?).to be(false)
  end

  it 'requires a runner opt-in before exposing a named function of a private package' do
    allow(root).to receive(:mcp_tools?).and_return(false)
    child = component(parent: root, name: :Child)
    child.runner_modules.first.definition(:inspect_item, mcp_exposed: true, mcp_prefix: 'unapproved_report')
    expect(discover(child)).to be_empty
    expect(catalogue.find_tool('unapproved_report')).to be_nil
  end

  it 'allows a separately packaged extension in a private namespace to choose its own defaults' do
    allow(root).to receive_messages(mcp_tools?: false, remote_invocable?: false)
    other = component(parent: root, name: :Separate, path: '/another/lib/legion/extensions/catalogue_sample/separate')
    expect(discover(other)).to eq(['legion-catalogue_sample_separate-sample-inspect_item'])
    expect(other.remote_invocable?).to be(true)
  end

  it 'retracts stale entries from both catalogues without removing unrelated registrations' do
    child = component(parent: root, name: :Child, policy: true)
    manual = Class.new(Legion::Tools::Base) { tool_name 'manual.sample' }
    registry.register(manual)
    catalogue.register_tool(manual.tool_name, tool_class: manual, source: :manual)
    name = 'legion-catalogue_sample_child-sample-inspect_item'
    2.times { expect(discover(child)).to eq([name, manual.tool_name]) }
    expect(catalogue.find_tool(name)).not_to be_nil

    Legion::Settings.with_overlay(extensions: { catalogue_sample: { enabled: false } }) do
      expect(discover(child)).to eq([manual.tool_name])
      expect(catalogue.find_tool(name)).to be_nil
    end

    expect(discover(child)).to eq([name, manual.tool_name])
    registry.clear
    expect(catalogue.find_tool(name)).to be_nil
    expect(catalogue.find_tool(manual.tool_name)[:tool_class]).to equal(manual)
  ensure
    catalogue.unregister_tool(manual.tool_name) if manual
  end

  it 'rebinds a public prefix to the newly eligible runner instead of retaining its old owner' do
    allow(root).to receive(:mcp_tools?).and_return(false)
    earlier = component(parent: root, name: :Earlier)
    current = component(parent: root, name: :Current)
    [earlier, current].each do |unit|
      runner = unit.runner_modules.first
      runner.extend(runner_policy)
      runner.definition(:inspect_item, mcp_exposed: true, mcp_prefix: 'public_report')
    end

    expect(discover(earlier)).to eq(['public_report'])
    old = registry.find('public_report')
    expect(old.extension).to eq(earlier.lex_name)
    Legion::Settings.with_overlay(extensions: { catalogue_sample: { earlier: { enabled: false } } }) do
      2.times do
        expect(discover(earlier, current)).to eq(['public_report'])
        replacement = registry.find('public_report')
        expect(replacement.extension).to eq(current.lex_name)
        expect(catalogue.find_tool('public_report')[:tool_class]).to equal(replacement)
      end
    end
  end

  it 'does not overwrite an independent registration that already owns the same prefix' do
    child = component(parent: root, name: :Child)
    child.runner_modules.first.definition(:inspect_item, mcp_exposed: true, mcp_prefix: 'manual_report')
    catalogue.register_tool('manual_report', source: :manual)
    expect(discover(child)).to be_empty
    expect(catalogue.find_tool('manual_report')[:source]).to eq(:manual)
  ensure
    catalogue.unregister_tool('manual_report')
  end

  it 'removes discovered metadata when one extension is unloaded' do
    child = component(parent: root, name: :Child)
    name = discover(child).fetch(0)
    expect(catalogue.find_tool(name)).not_to be_nil
    expect(registry.unregister_extension(child.lex_name)).to eq(1)
    expect(catalogue.find_tool(name)).to be_nil
  end

  it 'loads installed private and public packages into the actual host and MCP catalogues twice' do
    script = File.expand_path('../../support/extension_tool_catalogue.rb', __dir__)
    Dir.mktmpdir('catalogue-') do |home|
      env = {
        'HOME' => home, 'TMPDIR' => home, 'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
        'BUNDLE_GEMFILE' => Bundler.default_gemfile.expand_path.to_s, 'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s,
        'BUNDLE_IGNORE_CONFIG' => 'true', 'BUNDLE_FROZEN' => 'true', 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite',
        'LEGION_SETTINGS_DIRS' => home, 'RACK_ENV' => 'test', 'LANG' => 'en_US.UTF-8'
      }
      path = Bundler.settings.path
      env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
      out, err, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', script, chdir: home, unsetenv_others: true)
      expect(status).to be_success, err.lines.first.to_s
      expect(out).to include('PASS extension catalogue')
    end
  end
end
