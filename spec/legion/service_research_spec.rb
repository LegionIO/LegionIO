# frozen_string_literal: true

require 'spec_helper'
require 'legion/identity/middleware'
require 'legion/service'

RSpec.describe Legion::Service, 'GAIA research tools' do
  subject(:service) { described_class.allocate }

  let(:client) { { shutting_down: false } }
  let(:api) { { enabled: true, bind: '127.0.0.1', auth: { enabled: false } } }
  let(:names) { %w[legion-knowledge-query-retrieve] }
  let(:session) { double('MCP session') }
  let(:owner) { 'system:orchard' }
  let(:claim) do
    { worker_id: 'gaia-garden', operation_id: 'growing-season', names: names,
      authorized_owner: ->(identity:) { identity == owner } }
  end

  before do
    require 'legion/mcp'

    service.instance_variable_set(:@gaia_requested, true)
    service.instance_variable_set(:@api_enabled, true)
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive_messages(started?: true, router_mode?: false, boot: nil, status: { learning_ready: true })
    allow(Legion::Mode).to receive(:current).and_return(:agent)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:client).and_return(client)
    allow(Legion::Settings).to receive(:[]).with(:gaia).and_return(enabled: true, learning: { enabled: true })
    allow(Legion::Settings).to receive(:[]).with(:api).and_return(api)
    allow(Legion::Settings).to receive(:[]).with(:data).and_return(connected: false, tenant_id: 'local')
    allow(Legion::Identity::Process).to receive_messages(canonical_name: 'orchard', kind: :human, source: :system)
    allow(Legion::MCP::Server).to receive(:for_tools).and_return(session)
  end

  it 'binds the actual local principal without a database or global MCP rebuild' do
    expect(Legion::MCP::Server).not_to receive(:build)
    expect(service.send(:gaia_research, **claim)).to equal(session)
    expect(Legion::MCP::Server).to have_received(:for_tools).with(
      identity: { user_id: owner, worker_id: 'gaia-garden', tenant_id: 'local' }, names: names, conversation_id: 'growing-season'
    )
  end

  it 'resolves the current owner on every call, even for the same operation' do
    expect(service.send(:gaia_research, **claim)).to equal(session)
    allow(Legion::Identity::Process).to receive(:canonical_name).and_return('new-owner')
    expect(service.send(:gaia_research, **claim)).to be_nil
    expect(Legion::MCP::Server).to have_received(:for_tools).once
  end

  it 'expires the retained session if the database principal changes under the same display name' do
    current = nil
    allow(Legion::MCP::Server).to receive(:for_tools) do |**_options, &check|
      current = check
      session
    end
    allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(41)
    service.send(:gaia_research, **claim)
    expect(current.call).to be(true)
    allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(72)
    expect(current.call).to be(false)
  end

  it 'withholds tools when the owner or job is no longer active' do
    expect(service.send(:gaia_research, **claim, authorized_owner: ->(**) { false })).to be_nil
    expect(service.send(:gaia_research, **claim, names: [])).to be_nil
    client[:shutting_down] = true
    expect(service.send(:gaia_research, **claim)).to be_nil
    expect(Legion::MCP::Server).not_to have_received(:for_tools)
  end

  describe 'a cited document revision' do
    let(:sources) { [{ id: 'passage-7', revision: 'c' * 64, digest: 'd' * 64, document_id: 'e' * 64, source_label: 'guide.md' }] }
    let(:receipts) { Class.new }

    before do
      allow(Legion::Gaia).to receive(:agent_id).and_return(claim[:worker_id])
      stub_const('Legion::Extensions::Knowledge::Helpers::CorpusReceipts', receipts)
      allow(receipts).to receive(:current_sources?).and_return(true)
    end

    def current_source(**, &)
      service.send(:gaia_current_source, **claim.slice(:worker_id, :authorized_owner), sources: sources, **, &)
    end

    it 'uses the process principal for this installation and the exact cited sources' do
      expect(current_source).to be(true)
      expect(receipts).to have_received(:current_sources?).with(sources: sources, request_identity: have_attributes(principal_id: owner)).once
      expect(Legion::MCP::Server).not_to have_received(:for_tools)
    end

    it 'rejects changed or unavailable evidence' do
      allow(receipts).to receive(:current_sources?).and_return(false)
      expect(current_source).to be(false)
      hide_const('Legion::Extensions::Knowledge::Helpers::CorpusReceipts')
      expect(current_source).to be(false)
    end

    it 'only hands quotes to the reviewer after rechecking the current owner' do
      spans = [{ id: 'passage-7', offset: 10, length: 4, digest: 'f' * 64 }]
      allow(receipts).to receive(:current_sources?).with(hash_including(sources: sources, spans: spans)).and_yield(['pear']).and_return(true)
      expect { |deliver| current_source(spans: spans, &deliver) }.to yield_with_args(['pear'])

      allow(receipts).to receive(:current_sources?) do |**_, &deliver|
        deliver.call(['pear'])
        client[:shutting_down] = true
        true
      end
      expect { |deliver| current_source(spans: spans, &deliver) }.not_to yield_control
    end

    it 'rejects an unavailable span even when the underlying source is current' do
      expect(current_source(spans: [{ id: 'passage-7' }]) { raise 'unexpected quote' }).to be(false)
    end

    it 'does not inspect sources for another installation, an inactive owner or a shared host' do
      expect(current_source(worker_id: 'another')).to be(false)
      expect(current_source(authorized_owner: ->(**) { false })).to be(false)
      api[:bind] = '0.0.0.0'
      expect(current_source).to be(false)
      expect(receipts).not_to have_received(:current_sources?)
    end

    it 'discards the result if the owner changes during the lookup' do
      allow(receipts).to receive(:current_sources?) do
        allow(Legion::Identity::Process).to receive(:canonical_name).and_return('different')
        true
      end
      expect(current_source).to be(false)
    end
  end

  it 'never substitutes the process user for a shared or service identity' do
    api[:bind] = '0.0.0.0'
    expect(service.send(:gaia_research, **claim)).to be_nil
    api[:bind] = '::1'
    allow(Legion::Identity::Process).to receive(:kind).and_return(:service)
    expect(service.send(:gaia_research, **claim)).to be_nil
    expect(Legion::MCP::Server).not_to have_received(:for_tools)
  end
end
