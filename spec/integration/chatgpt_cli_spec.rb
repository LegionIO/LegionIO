# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

require_relative '../support/chatgpt_cli_wire'
require_relative '../support/chatgpt_cli_driver'

RSpec.describe 'ChatGPT CLI integration' do
  around do |example|
    Dir.mktmpdir('legion-chatgpt-wire') do |directory|
      wire = ChatgptCliWire.new(directory: directory)
      driver = ChatgptCliDriver.new(wire: wire)
      @chatgpt_wire = wire
      @chatgpt_driver = driver
      begin
        example.run
      ensure
        driver.close
        wire.close
        @chatgpt_driver = nil
        @chatgpt_wire = nil
      end
    end
  end

  def driver
    @chatgpt_driver
  end

  def wire
    @chatgpt_wire
  end

  it 'performs browser login through the executable and persists a token-free status projection' do
    result = driver.run('connect', 'chatgpt', '--instance', 'personal', '--no-color', '--json', callback: :browser).result

    expect(result).to be_success
    expect(Legion::JSON.load(result.stdout)).to include(instance: 'personal', status: 'authenticated')
    expect(result.output).to include('authenticated', 'personal', ChatgptCliWire::ACCOUNT)
    wire.secrets.each { |secret| expect(result.output).not_to include(secret) }
    expect(wire.requests.map { |request| request[:path] }).to eq(['/oauth/token'])
  end

  it 'performs device login through the Main surface and exposes only safe progress' do
    result = driver.run('connect', 'chatgpt', '--instance', 'headless', '--device', '--no-color', '--json',
                        entrypoint: :main).result

    expect(result).to be_success
    expect(Legion::JSON.load(result.stdout)).to include(instance: 'headless', status: 'authenticated')
    expect(result.stderr).to include(ChatgptCliWire::USER_CODE, 'https://auth.openai.com/codex/device')
    wire.secrets.each { |secret| expect(result.output).not_to include(secret) }
    expect(wire.requests.map { |request| request[:path] }).to eq(%w[/api/accounts/deviceauth/usercode /api/accounts/deviceauth/token /oauth/token])
  end

  it 'reads a durable status in a fresh process without refresh or network access' do
    login = driver.run('connect', 'chatgpt', '--instance', 'personal', '--no-color', callback: :browser).result
    request_count = wire.requests.length
    status = driver.run('connect', 'status', '--provider', 'chatgpt', '--instance', 'personal', '--no-color', '--json').result

    expect(login).to be_success
    expect(status).to be_success
    expect(status.output).to include('authenticated', 'Cached ChatGPT credential status only')
    expect(Legion::JSON.load(status.stdout)).to include(instance: 'personal', status: 'authenticated')
    expect(wire.requests.length).to eq(request_count)
  end

  it 'reports expired refreshable and reauthentication-required cached states without refreshing' do
    driver.seed_record(instance: 'expired', status: 'authenticated', expires_at: Time.now.to_f - 1)
    driver.seed_record(instance: 'revoked', status: 'reauth_required')

    expired = driver.run('connect', 'status', '--provider', 'chatgpt', '--instance', 'expired', '--no-color').result
    revoked = driver.run('connect', 'status', '--provider', 'chatgpt', '--instance', 'revoked', '--no-color').result

    expect(expired).to be_success
    expect(expired.output).to include('expired_refreshable')
    expect(revoked.status.exitstatus).to eq(1)
    expect(revoked.output).to include('reauth_required', 'requires a new login')
    expect(wire.requests).to be_empty
  end

  it 'disconnects one instance while preserving another and reports missing logout honestly' do
    personal = driver.run('connect', 'chatgpt', '--instance', 'personal', '--no-color', callback: :browser).result
    other = driver.run('connect', 'chatgpt', '--instance', 'other', '--device', '--no-color').result
    disconnected = driver.run('connect', 'disconnect', 'chatgpt', '--instance', 'personal', '--no-color').result
    personal_status = driver.run('connect', 'status', '--provider', 'chatgpt', '--instance', 'personal', '--no-color').result
    other_status = driver.run('connect', 'status', '--provider', 'chatgpt', '--instance', 'other', '--no-color').result
    missing = driver.run('connect', 'disconnect', 'chatgpt', '--instance', 'absent', '--no-color').result

    expect(personal).to be_success
    expect(other).to be_success
    expect(disconnected).to be_success
    expect(disconnected.output).to include('external sessions were not revoked')
    expect(personal_status.status.exitstatus).to eq(1)
    expect(personal_status.output).to include('missing')
    expect(other_status).to be_success
    expect(other_status.output).to include('authenticated')
    expect(missing.status.exitstatus).to eq(1)
    expect(missing.output).to include('No stored ChatGPT login')
  end

  it 'invalidates a pending login when disconnect is issued from another process' do
    login = driver.run('connect', 'chatgpt', '--instance', 'pending', '--no-color')
    line = login.wait_for(%r{https://auth\.openai\.com/oauth/authorize\?})
    url = line[%r{https://auth\.openai\.com/oauth/authorize\?[^\s]+}]
    wire.authorize(url: url)

    disconnect = driver.run('connect', 'disconnect', 'chatgpt', '--instance', 'pending', '--no-color').result
    login.send_callback(url: url)
    cancelled = login.result

    expect(disconnect.status.exitstatus).to eq(1)
    expect(disconnect.output).to include('No stored ChatGPT login', 'pending local logins were cancelled')
    expect(cancelled.status.exitstatus).to eq(1)
    expect(cancelled.output).to include('disconnected')
  end

  it 'returns an actionable failure for a missing provider dependency' do
    missing = driver.run('connect', 'chatgpt', '--instance', 'missing', '--no-color',
                         extra_env: driver.missing_dependency_env).result
    expect(missing.status.exitstatus).to eq(1)
    expect(missing.output).to include('lex-llm-openai')
  end

  it 'rejects OAuth failures without exposing upstream error bodies' do
    wire.scenario = :oauth_error
    oauth = driver.run('connect', 'chatgpt', '--instance', 'oauth-error', '--no-color', callback: :browser).result
    expect(oauth.status.exitstatus).to eq(1)
    expect(oauth.output).to include('ChatGPT authentication')
    wire.secrets.each { |secret| expect(oauth.output).not_to include(secret) }
  end

  it 'fails when local credential storage cannot persist the login' do
    driver.break_storage!
    storage = driver.run('connect', 'chatgpt', '--instance', 'storage', '--no-color').result
    expect(storage.status.exitstatus).to eq(1)
    expect(storage.output).to include('credential storage')
  end

  it 'cancels browser login with a non-success exit status' do
    interrupted = driver.run('connect', 'chatgpt', '--instance', 'cancelled', '--no-color')
    interrupted.wait_for(%r{https://auth\.openai\.com/oauth/authorize\?})
    interrupted.interrupt
    cancelled = interrupted.result
    expect(cancelled.status.exitstatus).to eq(130)
    expect(cancelled.output).to include('cancelled')
  end
end
