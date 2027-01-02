# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli'
require 'legion/cli/debug_command'
require 'legion/tools'
require 'open3'
require 'rbconfig'

RSpec.describe 'Current Host contract regressions' do
  it 'forwards the explicitly selected identity token file to the native dream client' do
    require 'legion/llm/call/daemon_client'
    require 'legion/cli/gaia_command'
    allow(Legion::LLM::Call::DaemonClient).to receive(:daemon_url).and_return('https://127.0.0.1:8443')
    client = Object.new
    expect(Legion::CLI::Gaia).to receive(:new).with([], { host: '127.0.0.1', port: 8443, tls: true,
                                                       identity_token_file: '/selected/token-file' }).and_return(client)
    chat = Legion::CLI::Chat.new([], { identity_token_file: '/selected/token-file' })
    expect(chat.send(:dream_client)).to equal(client)
  end

  it 'loads the formatter JSON dependency in a genuine standalone process' do
    library = File.expand_path('../../lib', __dir__)
    script = "require 'legion/cli/output'; puts Legion::CLI::Output.encode_json({ok: true})"
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-I', library, '-e', script)
    expect(status.success?).to be(true), stderr
    expect(::JSON.parse(stdout)).to eq('ok' => true)
  end

  it 'redacts approved source and project containers before generic recursion on both config surfaces' do
    settings = { api:              { approved_sources: [{ path: 'private-source', owner: 'private-owner' }],
                        project_bindings: [{ project: 'private-project' }], safe: false },
                 approved_sources: [{ path: 'private-root' }] }
    allow(Legion::Settings.loader).to receive(:to_hash).and_return(settings)
    full = Legion::JSON.load(Legion::Tools::Config.call[:content].first[:text])
    direct = Legion::JSON.load(Legion::Tools::Config.call(section: 'approved_sources')[:content].first[:text])
    expect(full[:api]).to eq(approved_sources: '[REDACTED]', project_bindings: '[REDACTED]', safe: false)
    expect(direct[:value]).to eq('[REDACTED]')
    debug = Legion::CLI::Debug.allocate.send(:redact_deep, settings)
    expect(debug[:api]).to eq(full[:api])
    expect(Legion::JSON.dump(debug)).not_to include('private-source', 'private-owner', 'private-project', 'private-root')
  end
end
