# frozen_string_literal: true

lib = File.expand_path('lib', __dir__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require 'legion/version'

Gem::Specification.new do |spec|
  spec.name = 'legionio'
  spec.version       = Legion::VERSION
  spec.authors       = ['Esity']
  spec.email         = ['matthewdiverson@gmail.com']

  spec.summary       = 'Modular Ruby framework: distributed async job engine with optional LLM gateway, MCP server, and RBAC'
  spec.description   = 'LegionIO chains tasks into dependency graphs across a RabbitMQ fleet, or fully in-process via ' \
                       'lite mode with zero infrastructure. Optional layers install as independent gems: legion-llm adds ' \
                       'tiered LLM routing with mid-stream failover and context curation, legion-mcp adds an MCP server, ' \
                       'legion-rbac adds access control. All open source, no feature gates.'
  spec.homepage      = 'https://github.com/LegionIO/LegionIO'
  spec.license       = 'Apache-2.0'
  spec.require_paths = ['lib']
  spec.required_ruby_version = '>= 3.4'

  spec.metadata = {
    'bug_tracker_uri'       => 'https://github.com/LegionIO/LegionIO/issues',
    'changelog_uri'         => 'https://github.com/LegionIO/LegionIO/blob/main/CHANGELOG.md',
    'documentation_uri'     => 'https://github.com/LegionIO/LegionIO',
    'homepage_uri'          => 'https://github.com/LegionIO/LegionIO',
    'source_code_uri'       => 'https://github.com/LegionIO/LegionIO',
    'wiki_uri'              => 'https://github.com/LegionIO/LegionIO',
    'rubygems_mfa_required' => 'true'
  }

  spec.files = `git ls-files -z`.split("\x0").reject do |f|
    f.match(%r{^(test|spec|features)/})
  end

  spec.bindir        = 'exe'
  spec.executables   = %w[legion legionio]

  spec.add_dependency 'legion-mcp', '>= 0.9.13'

  spec.add_dependency 'kramdown', '>= 2.0'

  spec.add_dependency 'bootsnap', '>= 1.18'
  spec.add_dependency 'concurrent-ruby', '>= 1.2'
  spec.add_dependency 'concurrent-ruby-ext', '>= 1.2'
  spec.add_dependency 'daemons', '>= 1.4'
  spec.add_dependency 'graphql', '>= 2.0'
  spec.add_dependency 'oj', '>= 3.16'
  spec.add_dependency 'puma', '>= 6.0'
  spec.add_dependency 'rackup', '>= 2.0'
  spec.add_dependency 'reline', '>= 0.5'
  spec.add_dependency 'rouge', '>= 4.0'
  spec.add_dependency 'sinatra', '>= 4.0'
  spec.add_dependency 'thor', '>= 1.3'
  spec.add_dependency 'tsort'
  spec.add_dependency 'tty-spinner', '~> 0.9'

  spec.add_dependency 'legion-cache', '>= 1.3.22'
  spec.add_dependency 'legion-crypt', '>= 1.6.2'
  spec.add_dependency 'legion-data', '>= 1.11.12'
  spec.add_dependency 'legion-json', '>= 1.2.1'
  spec.add_dependency 'legion-logging', '>= 1.5.0'
  spec.add_dependency 'legion-settings', '>= 1.4.5'
  spec.add_dependency 'legion-transport', '>= 1.4.33'

  spec.add_dependency 'legion-apollo', '>= 0.5.15'
  spec.add_dependency 'legion-gaia', '>= 0.13.24'
  spec.add_dependency 'legion-llm', '>= 0.16.90'
  spec.add_dependency 'legion-tty', '>= 0.5.4'
  spec.add_dependency 'lex-node', '>= 0.3.11'
end
