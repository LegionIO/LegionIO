# frozen_string_literal: true

# Run only in a disposable process. Prepare real extensions without
# activating an actor, connecting to a service or executing a tool.
require 'legion/logging'
require File.join(Gem.loaded_specs.fetch('legionio').full_gem_path, 'scripts/gaia_partner_smoke')

abort 'Expected an isolated catalogue fixture' unless File.identical?(Dir.home, Dir.pwd) && File.basename(Dir.pwd).start_with?('catalogue-')

GaiaPartnerSmoke.isolate!

# Standalone clients can load Lex and tools before the host loader exists.
require 'legion/extensions/helpers/lex'
require 'legion/tools'
module Legion
  module Extensions
    module StandaloneCatalogue
      module Reports
        def self.settings(**) = { functions: { read: { desc: 'Read the fixture' } } }
      end

      def self.runner_modules(**) = [Reports]
      def self.settings_path(**) = [:standalone_catalogue]
    end
  end
end

2.times do
  Legion::Tools::Discovery.discover_and_register
  raise 'Standalone tool discovery failed' unless Legion::Tools::Registry.find('legion-standalone_catalogue-reports-read')
end
Legion::Tools::Registry.clear

require 'legion'
require 'legion/mcp'

loader = Legion::Extensions
entries = loader.find_extensions.select do |entry|
  entry[:gem_name].start_with?('lex-agentic-') || entry[:gem_name] == 'lex-knowledge'
end
loader.instance_variable_set(:@pending_actors, [])
loader.instance_variable_set(:@pending_registrations, [])
entries.each { |entry| raise 'Fixture extension failed to load' unless loader.load_extension(entry) }

# Inspect the built modules too. A shallow module list alone could hide
# a missing package opt-out or an inherited default on a bundled child.
private_prefixes = entries.flat_map do |entry|
  next [] unless entry[:gem_name].start_with?('lex-agentic-')

  owner = Object.const_get(entry.fetch(:const_path), false)
  raise 'An agentic package is missing its MCP opt-out' if owner.mcp_tools?

  bundled = owner.constants(false).filter_map do |key|
    next if owner.autoload?(key, false)

    child = owner.const_get(key, false)
    next unless child.is_a?(Legion::Extensions::Core) && child.name == "#{owner.name}::#{key}"
    next if child.runner_modules.empty? || File.dirname(child.extension_path) != owner.extension_path

    raise 'A bundled runner ignored its owner' if child.method(:mcp_tools?).owner == Legion::Extensions::Core && child.mcp_tools?

    child
  end

  [owner, *bundled].filter_map do |unit|
    next if unit.mcp_tools? || unit.runner_modules.any? { |runner| runner.respond_to?(:mcp_tools?) && runner.mcp_tools? }

    "legion-#{unit.lex_name}-"
  end
end

affected = Legion::Extensions::Agentic::Affect::Reappraisal
raise 'A bundled runner was lost' unless affected.runner_modules.include?(affected::Runners::CognitiveReappraisal)
raise 'No private tool owners found' if private_prefixes.empty?

# Discovery feeds both the model-facing inventory and MCP's adapted names.
passes = 2.times.map do
  Legion::Tools::Discovery.discover_and_register
  Legion::MCP::Server.rebuild_tool_registry
  inventory = Legion::Settings::Extensions.tools.map { |entry| entry[:name] }
  registry = Legion::Tools::Registry.all_tools.map(&:tool_name)
  listed = Legion::MCP::Server.tool_registry.map(&:tool_name)
  [inventory, registry, listed].map do |names|
    raise 'Private tools entered a public catalogue' if names.any? { |name| name.start_with?(*private_prefixes) }

    visible = names.grep(/\Alegion-knowledge-/).sort
    raise 'Public Knowledge tools were dropped or duplicated' if visible.empty? || visible.uniq != visible

    visible
  end
end
raise 'Repeated discovery changed the catalogue' unless passes.flatten(1).uniq.one?

# Exercise a short public prefix through the same loaded package.
report = 'public_report'
runner = affected::Runners::CognitiveReappraisal
runner.definition(:reappraisal_status, mcp_prefix: report, mcp_exposed: true)
discover = lambda do
  Legion::Tools::Discovery.discover_and_register
  Legion::MCP::Server.rebuild_tool_registry
  tool = Legion::Tools::Registry.find(report)
  entry = Legion::Settings::Extensions.find_tool(report)
  advertised = Legion::MCP::Server.tool_registry.any? { |item| item.tool_name == report }
  raise 'Inconsistent catalogue ownership' unless tool == entry&.fetch(:tool_class) && advertised == !tool.nil?

  entry
end
raise 'A declaration alone bypassed the package opt-out' if discover.call

affected.define_singleton_method(:mcp_tools?) { true }
raise 'An explicit child grant was ignored' unless discover.call && !affected.remote_invocable?

affected.define_singleton_method(:mcp_tools?) { false }
raise 'A child opt-out was ignored' if discover.call

loader.record_extension_resource('lex-agentic-affect', :tools, 'manual_sample')
runner.define_singleton_method(:mcp_tools?) { true }
2.times do
  entry = discover.call
  raise 'Explicit report did not register on its package' unless entry && entry[:extension] == 'lex-agentic-affect'
  raise 'An unlisted sibling was offered' unless Legion::Tools::Registry.for_extension(affected.lex_name).one?
end
raise 'Owner did not record the tool' unless loader.extension_handle('lex-agentic-affect').tools.count(report) == 1

Legion::Settings.with_overlay(extensions: { agentic: { affect: { enabled: false } } }) do
  raise 'The operator disabled this package' if discover.call
  raise 'Revoked tool leaked through the package handle' unless loader.extension_handle('lex-agentic-affect').tools == ['manual_sample']
end
loader.update_extension_handle('lex-agentic-affect', state: :stopped)
raise 'A stopped extension advertised a tool' if discover.call

loader.update_extension_handle('lex-agentic-affect', state: :loaded)
raise 'Active owner failed to restore the report' unless discover.call

loader.unregister_capabilities('lex-agentic-affect')
raise 'Unloaded tool survived in the registry' if Legion::Tools::Registry.find(report) || Legion::Settings::Extensions.find_tool(report)

raise 'Unregister removed a manual handle entry' unless loader.extension_handle('lex-agentic-affect').tools == ['manual_sample']

runner.define_singleton_method(:mcp_tools?) { false }
raise 'A revoked runner remained visible' if discover.call

# A package nested under a namespace can also opt in one of its own
# functions, with a short alias previously used by a different owner.
forecast = Legion::Extensions::Agentic::Learning::Runners::Forecast
forecast.define_singleton_method(:mcp_tools?) { true }
forecast.definition(:forecast_follow_up, mcp_exposed: true, mcp_prefix: report, remote_invocable: false)
raise 'Root runner did not register on its package' unless discover.call&.fetch(:extension) == 'lex-agentic-learning'
raise 'An MCP grant changed remote invocation' if forecast.definition_for(:forecast_follow_up)[:remote_invocable]

forecast.define_singleton_method(:mcp_tools?) { false }
raise 'A revoked owner runner remained visible' if discover.call

$stdout.write("PASS extension catalogue\n")
