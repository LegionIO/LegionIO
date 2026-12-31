# frozen_string_literal: true

source 'https://rubygems.org'

gemspec
gem 'pg'

gem 'kramdown', '>= 2.0'
gem 'mysql2'

# CI stages the companion versions pinned for this PR. Development checkouts
# can instead supply the same gems alongside LegionIO.
companions = File.expand_path('.ci-dependencies', __dir__)
{
  '.ci-dependencies'      => %w[legion-transport lex-node],
  '..'                    => %w[legion-data legion-apollo legion-gaia legion-mcp],
  '../extensions'         => %w[lex-apollo lex-detect lex-knowledge lex-mesh lex-privatecore],
  '../extensions-agentic' => %w[
    lex-agentic-affect lex-agentic-attention lex-agentic-defense lex-agentic-executive
    lex-agentic-homeostasis lex-agentic-imagination lex-agentic-inference lex-agentic-integration lex-agentic-language
    lex-agentic-learning lex-agentic-memory lex-agentic-self lex-agentic-social lex-coldstart
    lex-extinction lex-mind-growth lex-synapse lex-tick
  ]
}.each do |directory, names|
  root = File.directory?(companions) ? companions : File.expand_path(directory, __dir__)
  names.each do |name|
    path = File.join(root, name)
    gem name, path: path if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
  end
end

gem 'legion-logging', path: '../legion-logging' if File.directory?(File.expand_path('../legion-logging', __dir__))
gem 'legion-settings', path: '../legion-settings' if File.directory?(File.expand_path('../legion-settings', __dir__))

llm_companion = File.expand_path('.ci-dependencies/legion-llm', __dir__)
if File.directory?(llm_companion) && File.file?(File.join(llm_companion, 'legion-llm.gemspec'))
  gem 'legion-llm', path: llm_companion
elsif File.directory?(File.expand_path('../legion-llm', __dir__))
  gem 'legion-llm', path: '../legion-llm'
end

gem 'legion-tty', path: '../legion-tty' if File.directory?(File.expand_path('../legion-tty', __dir__))

canonical = File.join(companions, 'lex-llm')
if File.directory?(canonical) && File.file?(File.join(canonical, 'lex-llm.gemspec'))
  gem 'lex-llm', path: canonical
elsif File.directory?(File.expand_path('../extensions-ai/lex-llm', __dir__))
  gem 'lex-llm', path: '../extensions-ai/lex-llm'
end

# Optional development fixture for scripts/gaia_research_smoke.rb.
plexus = File.expand_path('../extensions-ai/lex-llm-plexus', __dir__)
gem 'lex-llm-plexus', path: plexus if File.directory?(plexus) && File.file?(File.join(plexus, 'lex-llm-plexus.gemspec'))

gem 'lex-llm-ledger', path: '../extensions-ai/lex-llm-ledger' if File.directory?(File.expand_path('../extensions-ai/lex-llm-ledger', __dir__))

# Prefer the framework repository layout. Older checkouts kept these LEXes in extensions/.
framework = File.directory?(companions) ? [companions] : %w[../extensions-framework ../extensions]
%w[lex-lex lex-tasker lex-scheduler lex-conditioner lex-transformer].each do |name|
  paths = framework.map { |directory| File.expand_path(File.join(directory, name), __dir__) }
  path = paths.find { |candidate| File.directory?(candidate) && File.file?(File.join(candidate, "#{name}.gemspec")) }
  if path
    gem name, path: path
  elsif name == 'lex-lex'
    gem name, '>= 0.3.8', group: :test
  end
end

if File.directory?(File.expand_path('../extensions-identity/lex-identity-entra', __dir__))
  gem 'lex-identity-entra', path: '../extensions-identity/lex-identity-entra'
end
if File.directory?(File.expand_path('../extensions-identity/lex-identity-kerberos', __dir__))
  gem 'lex-identity-kerberos', path: '../extensions-identity/lex-identity-kerberos'
end

gem 'lex-kerberos', path: '../extensions-identity/lex-kerberos' if File.directory?(File.expand_path('../extensions-identity/lex-kerberos', __dir__))

if File.directory?(File.expand_path('../extensions-identity/lex-identity-system', __dir__))
  gem 'lex-identity-system', path: '../extensions-identity/lex-identity-system'
end

%w[anthropic azure-foundry bedrock gemini mlx ollama openai vertex vllm].each do |provider|
  name = "lex-llm-#{provider}"
  paths = [File.join(companions, name), File.expand_path("../extensions-ai/#{name}", __dir__)]
  provider_path = paths.find { |path| File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec")) }
  gem "lex-llm-#{provider}", path: provider_path if provider_path
end

group :test do
  gem 'faraday'
  gem 'faraday-net_http'
  gem 'graphql'
  gem 'legion-rbac', '>= 0.3.5'
  { 'lex-codegen' => '../extensions-code', 'lex-eval' => '../extensions' }.each do |name, directory|
    local = File.expand_path("#{directory}/#{name}", __dir__)
    staged = File.expand_path(".ci-dependencies/#{name}", __dir__)
    source = [staged, local].find { |root| File.directory?(root) && File.file?(File.join(root, "#{name}.gemspec")) }
    if source
      gem name, path: source
    else
      gem name
    end
  end
  # The local validation runner needs a compatible installed Exec source.
  # Keep standalone bundles free of an unrequested shell extension.
  exec_source = %w[.ci-dependencies/lex-exec ../extensions/lex-exec].map { |dir| File.expand_path(dir, __dir__) }.find do |path|
    File.directory?(path) && File.file?(File.join(path, 'lex-exec.gemspec')) &&
      File.file?(File.join(path, 'lib/legion/extensions/exec/helpers/project_verification.rb'))
  end
  gem 'lex-exec', path: exec_source if exec_source
  %w[lex-factory lex-github lex-validator].each do |name|
    paths = [".ci-dependencies/#{name}", "../extensions-code/#{name}"].map { |path| File.expand_path(path, __dir__) }
    source = paths.find { |path| File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec")) }
    gem name, path: source if source
  end
  gem 'rack-test'
  gem 'rake'
  gem 'rspec'
  gem 'rubocop'
  gem 'rubocop-legion'
  gem 'rubocop-rspec'
  gem 'simplecov'
  # Preview interpreters need the adapter compiled for their native ABI.
  gem 'sqlite3', '>= 2.0', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?
end
