# frozen_string_literal: true

require 'spec_helper'
require 'legion/identity/middleware'
require 'legion/identity/process'
require 'legion/service'

RSpec.describe Legion::Service, 'Coldstart owner selection' do
  let(:service) { described_class.allocate }
  let(:gaia) { Module.new }
  let(:registry) { double('GAIA registry') }
  let(:api) { { enabled: true, bind: '127.0.0.1', auth: { enabled: false } } }
  let(:config) { { enabled: true, learning: { enabled: true } } }

  before do
    service.instance_variable_set(:@api_enabled, true)
    service.instance_variable_set(:@gaia_requested, true)
    service.instance_variable_set(:@gaia_boot_attempted, true)
    stub_const('Legion::Gaia', gaia)
    allow(gaia).to receive_messages(started?: true, registry: registry, router_mode?: false)
    allow(gaia).to receive(:refresh_bootstrap)
    allow(gaia).to receive(:bootstrap_owner)
    allow(registry).to receive(:rediscover)
    allow(Legion::Mode).to receive(:current).and_return(:lite)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:api).and_return(api)
    allow(Legion::Settings).to receive(:[]).with(:gaia).and_return(config)
    allow(Legion::Identity::Process).to receive_messages(canonical_name: 'local-reader', kind: :human, source: :system)
  end

  it 'refreshes live controls after discovering extensions and uses the same principal as the mounted API' do
    env = { 'PATH_INFO' => '/v1/responses' }
    Legion::Identity::Middleware.new(->(_env) { [200, {}, []] }, bind: api[:bind]).call(env)
    principal = Legion::Identity::Request.from_env(env).to_caller_hash.dig(:requested_by, :principal_id)
    expect(principal).to eq('system:local-reader')
    expect(registry).to receive(:rediscover).ordered
    expect(gaia).to receive(:refresh_bootstrap).ordered
    expect(gaia).to receive(:bootstrap_owner).with(identity: principal).ordered
    service.rediscover_gaia
  end

  it 'reselects the current process owner after identity upgrades' do
    expect(gaia).to receive(:bootstrap_owner).with(identity: 'system:local-reader').ordered
    service.rediscover_gaia
    allow(Legion::Identity::Process).to receive(:canonical_name).and_return('another-reader')
    expect(gaia).to receive(:bootstrap_owner).with(identity: 'system:another-reader').ordered
    service.rediscover_gaia
  end

  it 'resolves a personal local process even without a broker or shared database' do
    allow(Legion::Data).to receive(:connected?).and_return(false) if defined?(Legion::Data)
    expect(service).to receive(:setup_identity).once
    service.setup_identity_before_llm(extensions: false, transport: false)
  end

  it 'leaves signed and shared listeners without a selected owner at startup' do
    api[:auth][:enabled] = true
    service.rediscover_gaia
    api[:auth][:enabled] = false
    api[:bind] = '0.0.0.0'
    service.rediscover_gaia
    api[:bind] = '::'
    service.rediscover_gaia
    expect(gaia).to have_received(:refresh_bootstrap).exactly(3).times
    expect(gaia).not_to have_received(:bootstrap_owner)
  end

  it 'never lends a service identity or an anonymous fallback to personal storage' do
    [[:worker, 'worker'], [:service, 'background'], [:human, 'anonymous'], [:human, 'system'], [:human, '']].each do |kind, name|
      allow(Legion::Identity::Process).to receive_messages(canonical_name: name, kind: kind)
      service.rediscover_gaia
    end
    expect(gaia).not_to have_received(:bootstrap_owner)
  end

  it 'skips personal setup for workers, routers, disabled learning and disabled APIs' do
    %i[worker infra].each do |mode|
      allow(Legion::Mode).to receive(:current).and_return(mode)
      service.rediscover_gaia
    end
    allow(Legion::Mode).to receive(:current).and_return(:agent)
    allow(gaia).to receive(:router_mode?).and_return(true)
    service.rediscover_gaia
    allow(gaia).to receive(:router_mode?).and_return(false)
    config[:learning][:enabled] = false
    service.rediscover_gaia
    config[:learning][:enabled] = true
    service.instance_variable_set(:@api_enabled, false)
    service.rediscover_gaia
    expect(gaia).not_to have_received(:bootstrap_owner)
  end

  it 'does nothing when GAIA is not active' do
    allow(gaia).to receive(:started?).and_return(false)
    service.rediscover_gaia
    expect(registry).not_to have_received(:rediscover)
    expect(gaia).not_to have_received(:refresh_bootstrap)
    expect(gaia).not_to have_received(:bootstrap_owner)
  end
end
