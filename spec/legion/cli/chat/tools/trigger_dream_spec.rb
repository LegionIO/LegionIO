# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli'
require 'legion/cli/chat/daemon_chat'
require 'legion/cli/chat/tool_registry'

RSpec.describe Legion::CLI::Chat::Tools::TriggerDream do
  subject(:tool) { bound_tool }

  let(:http) { instance_double(Net::HTTP) }
  let(:permissions) { Legion::CLI::Chat::Permissions }
  let(:daemon) { Legion::LLM::Call::DaemonClient }
  let(:chat) { Legion::CLI::Chat.new }

  def bound_tool(interactive: true, **)
    chat.send(:create_chat, interactive: interactive).instance_variable_get(:@tools).find { |item| item.tool_name == described_class.tool_name }
  end

  def response(data:, code: '200', **)
    instance_double(Net::HTTPResponse, code: code, body: Legion::JSON.dump({ data: data }))
  end

  before do
    allow($stdin).to receive(:tty?).and_return(true)
    allow(daemon).to receive(:daemon_url).and_return('http://127.0.0.1:4573')
    allow(permissions).to receive_messages(mode: :interactive, confirm?: true)
    allow(Legion::CLI::Chat::ToolRegistry).to receive(:all_tools) { Legion::CLI::Chat::ToolRegistry.builtin_tools }
    allow(Net::HTTP).to receive(:new).and_return(http)
    allow(http).to receive(:use_ssl=)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
  end

  it 'uses the existing chat daemon and requests a review without a task or caller identity' do
    ack = { requested: true, status: 'queued', reason: 'queued', next_due_at: nil }
    allow(http).to receive(:request).and_return(response(data: ack.merge(task_id: 42), code: '202'))
    expect(Legion::JSON.load(tool.call)).to eq(ack)
    expect(permissions).to have_received(:confirm?).once
    expect(Net::HTTP).to have_received(:new).with('127.0.0.1', 4573, nil)
    expect(http).to have_received(:request).once do |request|
      expect([request.method, request.path, request.body]).to eq(['POST', '/api/gaia/dream', '{}'])
    end
    expect(Legion::CLI::Chat::ToolRegistry.builtin_tools).to include(described_class)
  end

  it 'returns only status metadata for journal without reading local reports or calling a task' do
    report = { status: 'waiting', reason: 'backoff', last_outcome: 'reviewed', last_attempt_at: '2026-12-21T11:00:00.000000Z', next_due_at: nil }
    payload = { activity: { dream: report.merge(text: 'private journal', id: 'hidden'), work: { focus: 'private' } }, goals: ['private'] }
    allow(http).to receive(:request).and_return(response(data: payload))
    expect(Dir).not_to receive(:glob)
    expect(Legion::JSON.load(tool.call(action: 'journal'))).to eq(report)
    expect(http).to have_received(:request).once do |request|
      expect([request.method, request.path, request.body]).to eq(['GET', '/api/gaia/mind', nil])
    end
  end

  it 'reports absent or malformed history without reading a file or printing the response' do
    unsafe = { last_attempt_at: nil, reason: 'private journal excerpt' }
    allow(http).to receive(:request).and_return(response(data: {}, code: '409'), response(data: { activity: { dream: unsafe } }))
    expect(tool.call(action: 'journal')).to include('No GAIA profile')
    expect(tool.call(action: 'journal')).to eq('Invalid GAIA review status')
  end

  it 'reports declined work, a temporary service failure and transport errors honestly' do
    ack = { requested: false, status: 'unavailable', reason: 'disabled', next_due_at: nil }
    allow(http).to receive(:request).and_return(response(data: ack, code: '409'), response(data: ack.merge(reason: 'rejected'), code: '503'))
    expect(Legion::JSON.load(tool.call(action: 'trigger'))).to eq(ack)
    expect(Legion::JSON.load(tool.call)).to eq(ack.merge(reason: 'rejected'))
    allow(http).to receive(:request).and_raise(Errno::ECONNREFUSED)
    expect(tool.call).to include('Could not reach')
  end

  it 'does not accept model-supplied authority, a destination or an unknown action' do
    expect(http).not_to receive(:request)
    expect(tool.call(action: 'delete')).to include('Choose only')
    expect(tool.call(action: 'trigger', identity: 'caller', client: http)).to include('Choose only')
    expect(tool.call(action: 'journal', host: 'other.example', project: 'other')).to include('Choose only')
  end

  it 'preserves the ordinary permission denial for both actions' do
    allow(permissions).to receive(:confirm?).and_return(false)
    expect(http).not_to receive(:request)
    %w[trigger journal].each { |action| expect(tool.call(action: action)).to include('denied by user') }
  end

  it 'withholds class, headless, piped and unrelated remote calls' do
    expect(http).not_to receive(:request)
    expect(described_class.call).to include('unavailable')
    expect(bound_tool(interactive: false).call(action: 'journal')).to include('unavailable')
    allow(daemon).to receive(:daemon_url).and_return('https://other.example')
    expect(bound_tool.call).to include('unavailable')
    allow($stdin).to receive(:tty?).and_return(false)
    expect(bound_tool.call(action: 'journal')).to include('unavailable')
    expect(permissions).not_to have_received(:confirm?)
  end
end
