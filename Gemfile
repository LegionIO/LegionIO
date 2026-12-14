# frozen_string_literal: true

source 'https://rubygems.org'

gemspec
gem 'pg'

gem 'kramdown', '>= 2.0'
gem 'mysql2'

gem 'legion-data', path: '../legion-data' if File.exist?(File.expand_path('../legion-data', __dir__))
gem 'legion-logging', path: '../legion-logging' if File.exist?(File.expand_path('../legion-logging', __dir__))
settings_path = %w[.ci-dependencies/legion-settings ../legion-settings].find do |path|
  File.directory?(File.expand_path(path, __dir__))
end
gem 'legion-settings', path: settings_path if settings_path

gem 'legion-apollo', path: '../legion-apollo' if File.exist?(File.expand_path('../legion-apollo', __dir__))
gem 'legion-gaia', path: '../legion-gaia' if File.exist?(File.expand_path('../legion-gaia', __dir__))
gem 'legion-llm', path: '../legion-llm' if File.exist?(File.expand_path('../legion-llm', __dir__))
gem 'legion-mcp', path: '../legion-mcp' if File.exist?(File.expand_path('../legion-mcp', __dir__))
gem 'legion-tty', path: '../legion-tty' if File.exist?(File.expand_path('../legion-tty', __dir__))

gem 'lex-apollo', path: '../extensions/lex-apollo' if File.exist?(File.expand_path('../extensions/lex-apollo', __dir__))
gem 'lex-llm', path: '../extensions-ai/lex-llm' if File.exist?(File.expand_path('../extensions-ai/lex-llm', __dir__))
# gem 'lex-microsoft_teams', path: '../extensions/lex-microsoft_teams' if File.exist?(File.expand_path('../extensions/lex-microsoft_teams', __dir__))

gem 'lex-lex', path: '../extensions/lex-lex' if File.exist?(File.expand_path('../extensions/lex-lex', __dir__))
gem 'lex-llm-ledger', path: '../extensions-ai/lex-llm-ledger' if File.exist?(File.expand_path('../extensions-ai/lex-llm-ledger', __dir__))
gem 'lex-scheduler', path: '../extensions/lex-scheduler' if File.exist?(File.expand_path('../extensions/lex-scheduler', __dir__))
gem 'lex-tasker', path: '../extensions/lex-tasker' if File.exist?(File.expand_path('../extensions/lex-tasker', __dir__))

if File.exist?(File.expand_path('../extensions-identity/lex-identity-entra', __dir__))
  gem 'lex-identity-entra', path: '../extensions-identity/lex-identity-entra'
end
if File.exist?(File.expand_path('../extensions-identity/lex-identity-kerberos', __dir__))
  gem 'lex-identity-kerberos', path: '../extensions-identity/lex-identity-kerberos'
end

gem 'lex-kerberos', path: '../extensions-identity/lex-kerberos' if File.exist?(File.expand_path('../extensions-identity/lex-kerberos', __dir__))

if File.exist?(File.expand_path('../extensions-identity/lex-identity-system', __dir__))
  gem 'lex-identity-system', path: '../extensions-identity/lex-identity-system'
end

%w[anthropic azure-foundry bedrock gemini mlx ollama vertex vllm].each do |provider|
  provider_path = "../extensions-ai/lex-llm-#{provider}"
  gem "lex-llm-#{provider}", path: provider_path if File.exist?(File.expand_path(provider_path, __dir__))
end

openai_path = %w[.ci-dependencies/lex-llm-openai ../extensions-ai/lex-llm-openai].find do |path|
  File.directory?(File.expand_path(path, __dir__))
end
if openai_path
  gem 'lex-llm-openai', path: openai_path
else
  gem 'lex-llm-openai', '>= 0.6.7', group: :test
end

group :test do
  gem 'faraday'
  gem 'faraday-net_http'
  gem 'graphql'
  gem 'legion-rbac'
  gem 'lex-codegen'
  gem 'lex-eval'
  gem 'rack-test'
  gem 'rake'
  gem 'rspec'
  gem 'rubocop'
  gem 'rubocop-legion'
  gem 'rubocop-rspec'
  gem 'simplecov'
end
