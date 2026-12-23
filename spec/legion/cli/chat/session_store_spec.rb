# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/cli/error'

StoreModel = Struct.new(:id)

# Stub RubyLLM::Chat if not already defined
unless defined?(RubyLLM::Chat)
  module RubyLLM
    class Message
      attr_reader :role, :content, :model_id, :tool_calls, :tool_call_id

      def initialize(opts = {})
        @role = opts[:role]&.to_sym
        @content = opts[:content]
        @model_id = opts[:model_id]
        @tool_calls = opts[:tool_calls]
        @tool_call_id = opts[:tool_call_id]
      end

      def to_h
        { role: role, content: content, model_id: model_id }.compact
      end
    end

    class Chat
      attr_reader :messages

      def initialize(**)
        @messages = []
      end

      def add_message(msg)
        message = msg.is_a?(Message) ? msg : Message.new(msg)
        @messages << message
        message
      end

      def reset_messages!
        @messages.clear
      end

      def model
        StoreModel.new(id: 'test-model')
      end

      def with_instructions(_text) = self
    end
  end
end

require 'legion/cli/chat/session_store'
require 'legion/cli/chat/session'

RSpec.describe Legion::CLI::Chat::SessionStore do
  let(:tmpdir) { Dir.mktmpdir }
  let(:chat) { RubyLLM::Chat.new }
  let(:session) { Legion::CLI::Chat::Session.new(chat: chat) }

  before do
    stub_const('Legion::CLI::Chat::SessionStore::SESSIONS_DIR', tmpdir)
    chat.add_message(role: :user, content: 'hello')
    chat.add_message(role: :assistant, content: 'hi there')
  end

  after { FileUtils.rm_rf(tmpdir) }

  it 'shares a saved conversation between positional and keyword clients' do
    path = described_class.save(session, 'prior')
    expect(described_class.session_path('prior')).to eq(path)
    data = described_class.load('prior')
    expect(data).to eq(described_class.load(name: 'prior'))
    chat.reset_messages!
    described_class.restore(session, data)
    expect(chat.messages.map { |item| item.to_h[:content] }).to eq(['hello', 'hi there'])

    described_class.delete('prior')
    expect(File.exist?(path)).to be(false)
  end

  describe '.save' do
    it 'writes session to a JSON file' do
      path = described_class.save(session: session, name: 'test-session')
      expect(File.exist?(path)).to be true
      expect(path).to end_with('test-session.json')
    end

    it 'creates private transcript files and directories for new conversations' do
      directory = File.join(tmpdir, 'private')
      stub_const('Legion::CLI::Chat::SessionStore::SESSIONS_DIR', directory)
      path = described_class.save(session: session, name: 'test-session')
      expect(File.stat(directory).mode & 0o777).to eq(0o700)
      expect(File.stat(path).mode & 0o777).to eq(0o600)
    end

    it 'includes messages in the saved data' do
      described_class.save(session: session, name: 'test-session')
      data = Legion::JSON.load(File.read(described_class.session_path(name: 'test-session')))
      expect(data[:messages].length).to eq(2)
      expect(data[:messages][0][:role].to_s).to eq('user')
      expect(data[:messages][0][:content]).to eq('hello')
      expect(data[:messages][1][:role].to_s).to eq('assistant')
    end

    it 'includes metadata' do
      described_class.save(session: session, name: 'test-session')
      data = Legion::JSON.load(File.read(described_class.session_path(name: 'test-session')))
      expect(data[:name]).to eq('test-session')
      expect(data[:model]).to eq('test-model')
      expect(data[:saved_at]).to be_a(String)
    end

    it 'includes message count' do
      described_class.save(session: session, name: 'test-session')
      data = Legion::JSON.load(File.read(described_class.session_path(name: 'test-session')))
      expect(data[:message_count]).to eq(2)
    end

    it 'generates summary from first user message' do
      described_class.save(session: session, name: 'test-session')
      data = Legion::JSON.load(File.read(described_class.session_path(name: 'test-session')))
      expect(data[:summary]).to eq('hello')
    end

    it 'truncates long summaries' do
      chat.reset_messages!
      chat.add_message(role: :user, content: 'a' * 200)
      described_class.save(session: session, name: 'long-summary')
      data = Legion::JSON.load(File.read(described_class.session_path(name: 'long-summary')))
      expect(data[:summary].length).to be <= 124
      expect(data[:summary]).to end_with('...')
    end

    it 'includes cwd in saved data' do
      described_class.save(session: session, name: 'test-session')
      data = Legion::JSON.load(File.read(described_class.session_path(name: 'test-session')))
      expect(data[:cwd]).to eq(Dir.pwd)
    end

    it 'creates sessions directory if missing' do
      FileUtils.rm_rf(tmpdir)
      described_class.save(session: session, name: 'test-session')
      expect(Dir.exist?(tmpdir)).to be true
    end
  end

  describe '.load' do
    it 'reads a saved session' do
      described_class.save(session: session, name: 'my-session')
      data = described_class.load(name: 'my-session')
      expect(data[:messages].length).to eq(2)
      expect(data[:name]).to eq('my-session')
    end

    it 'raises CLI::Error for missing session' do
      expect { described_class.load(name: 'nonexistent') }
        .to raise_error(Legion::CLI::Error, /not found/)
    end
  end

  describe '.restore' do
    it 'replaces chat messages with loaded data' do
      described_class.save(session: session, name: 'restore-test')
      data = described_class.load(name: 'restore-test')

      chat.add_message(role: :user, content: 'extra message')
      expect(chat.messages.length).to eq(3)

      described_class.restore(session: session, data: data)
      expect(chat.messages.length).to eq(2)
      msg = chat.messages[0]
      role = msg.respond_to?(:role) ? msg.role : msg[:role]
      expect(role.to_s).to eq('user')
    end
  end

  describe '.list' do
    it 'returns empty array when no sessions exist' do
      FileUtils.rm_rf(tmpdir)
      expect(described_class.list).to eq([])
    end

    it 'lists saved sessions sorted by most recent' do
      described_class.save(session: session, name: 'older')
      sleep 0.05
      described_class.save(session: session, name: 'newer')

      sessions = described_class.list
      expect(sessions.length).to eq(2)
      expect(sessions[0][:name]).to eq('newer')
      expect(sessions[1][:name]).to eq('older')
    end

    it 'includes summary, message count, and cwd in listing' do
      described_class.save(session: session, name: 'with-meta')
      sessions = described_class.list
      expect(sessions[0][:message_count]).to eq(2)
      expect(sessions[0][:summary]).to eq('hello')
      expect(sessions[0][:model]).to eq('test-model')
      expect(sessions[0][:cwd]).to eq(Dir.pwd)
    end
  end

  describe '.latest' do
    it 'returns the name of the most recent session' do
      described_class.save(session: session, name: 'older')
      sleep 0.05
      described_class.save(session: session, name: 'newer')

      expect(described_class.latest).to eq('newer')
    end

    it 'raises CLI::Error when no sessions exist' do
      FileUtils.rm_rf(tmpdir)
      expect { described_class.latest }
        .to raise_error(Legion::CLI::Error, /No saved sessions/)
    end
  end

  describe '.delete' do
    it 'removes a saved session' do
      described_class.save(session: session, name: 'deleteme')
      expect(File.exist?(described_class.session_path(name: 'deleteme'))).to be true

      described_class.delete(name: 'deleteme')
      expect(File.exist?(described_class.session_path(name: 'deleteme'))).to be false
    end

    it 'raises CLI::Error for missing session' do
      expect { described_class.delete(name: 'nonexistent') }
        .to raise_error(Legion::CLI::Error, /not found/)
    end
  end
end
