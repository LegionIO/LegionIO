# frozen_string_literal: true

require 'stringio'
require 'spec_helper'
require 'legion/auth/token_manager'
require 'legion/cli/connect_command'

RSpec.describe Legion::CLI::ConnectCommand do
  describe '#status' do
    before do
      allow(Legion::Auth::TokenManager).to receive(:new).and_return(
        instance_double(Legion::Auth::TokenManager, token_valid?: false, revoked?: false)
      )
    end

    context 'when the microsoft delegated token is present via the Entra TokenManager' do
      let(:entra_tm) { class_double('Legion::Extensions::Identity::Entra::Helpers::TokenManager') }

      before do
        stub_const('Legion::Extensions::Identity::Entra::Helpers::TokenManager', entra_tm)
        allow(entra_tm).to receive(:token_data).with(:delegated, refresh: false)
                                               .and_return({ access_token: 'abc', expires_at: Time.now + 3600 })
        allow(entra_tm).to receive(:expired?).and_return(false)
      end

      it 'reports microsoft as connected' do
        expect { described_class.new.invoke(:status, []) }.to output(/microsoft: connected/).to_stdout
      end
    end

    context 'when no microsoft delegated token exists' do
      before do
        stub_const('Legion::Extensions::Identity::Entra::Helpers::TokenManager',
                   class_double('Legion::Extensions::Identity::Entra::Helpers::TokenManager',
                                token_data: nil, expired?: true))
      end

      it 'reports microsoft as not connected' do
        expect { described_class.new.invoke(:status, []) }.to output(/microsoft: not connected/).to_stdout
      end
    end

    it 'reports non-microsoft providers via the legacy Auth::TokenManager' do
      hide_const('Legion::Extensions::Identity::Entra::Helpers::TokenManager')
      expect { described_class.new.invoke(:status, []) }.to output(/github: not connected/).to_stdout
    end
  end

  describe 'ChatGPT commands' do
    def command(options = {}, output: StringIO.new, error_output: StringIO.new)
      described_class.new([], options, output: output, error_output: error_output)
    end

    it 'requires an explicit nonempty instance' do
      errors = StringIO.new

      expect { command(error_output: errors).chatgpt }.to raise_error(SystemExit) do |error|
        expect(error.status).to eq(1)
      end

      expect(errors.string).to include('explicit nonempty --instance')
    end

    it 'keeps authorization instructions on the configured error stream' do
      output = StringIO.new
      errors = StringIO.new
      cmd = command(output: output, error_output: errors)

      cmd.chatgpt_progress(progress: {
                             status:            'authorization_required',
                             authorization_url: 'https://auth.example.test/authorize'
                           })

      expect(output.string).to be_empty
      expect(errors.string).to include('https://auth.example.test/authorize')
    end

    it 'renders only the fixed sanitized result fields on the configured output stream' do
      output = StringIO.new
      errors = StringIO.new
      cmd = command({ json: true }, output: output, error_output: errors)

      cmd.chatgpt_result(result: {
                           instance:     'personal',
                           auth_mode:    'chatgpt',
                           status:       'authenticated',
                           account_id:   'account',
                           workspace_id: 'workspace',
                           expires_at:   1_234,
                           access_token: 'do-not-print'
                         })

      expect(Legion::JSON.load(output.string)).to eq(
        instance:     'personal',
        auth_mode:    'chatgpt',
        status:       'authenticated',
        account_id:   'account',
        workspace_id: 'workspace',
        expires_at:   1_234
      )
      expect(errors.string).to be_empty
    end

    it 'delegates missing pre-status disconnects so in-flight login tombstones are written' do
      output = StringIO.new
      errors = StringIO.new
      auth = double('ChatgptAuth')
      cmd = command({ instance: 'personal' }, output: output, error_output: errors)
      allow(cmd).to receive(:chatgpt_auth).and_return(auth)
      allow(auth).to receive(:status).with(instance: 'personal').and_return(status: 'missing')
      expect(auth).to receive(:logout).with(instance: 'personal').and_return(
        instance: 'personal', auth_mode: 'chatgpt', status: 'missing'
      )

      expect { cmd.chatgpt_logout }.to raise_error(SystemExit) do |error|
        expect(error.status).to eq(1)
      end

      expect(errors.string).to include('pending local logins were cancelled')
    end

    it 'reports an unavailable optional provider dependency without exposing loader details' do
      errors = StringIO.new
      cmd = command({ instance: 'personal' }, error_output: errors)
      loader_error = LoadError.new('cannot load such file -- provider-secret')
      allow(loader_error).to receive(:path).and_return(described_class::CHATGPT_EXTENSION)
      allow(cmd).to receive(:require).and_call_original
      allow(cmd).to receive(:require).with(described_class::CHATGPT_EXTENSION).and_raise(loader_error)

      expect { cmd.chatgpt_status }.to raise_error(SystemExit) do |error|
        expect(error.status).to eq(1)
      end

      expect(errors.string).to include('requires lex-llm-openai')
      expect(errors.string).not_to include('provider-secret')
    end

    it 'reports operational failures without exposing raw exception text' do
      errors = StringIO.new
      auth = double('ChatgptAuth')
      cmd = command({ instance: 'personal' }, error_output: errors)
      allow(cmd).to receive(:chatgpt_auth).and_return(auth)
      allow(auth).to receive(:status).and_raise(StandardError, 'token-bearing provider details')

      expect { cmd.chatgpt_status }.to raise_error(SystemExit) do |error|
        expect(error.status).to eq(1)
      end

      expect(errors.string).to include('operation failed unexpectedly')
      expect(errors.string).not_to include('token-bearing provider details')
    end
  end

  describe '#microsoft' do
    it 'forwards tenant_id, client_id, and scope (as --scopes) to the teams auth flow' do
      expect(Legion::CLI::Auth).to receive(:start).with(
        ['teams', '--tenant_id', 'tid', '--client_id', 'cid', '--scopes', 'Calendars.Read'], anything
      )
      cmd = described_class.new([], { tenant_id: 'tid', client_id: 'cid', scope: 'Calendars.Read' })
      cmd.microsoft
    end

    it 'forwards only teams when no options are given' do
      expect(Legion::CLI::Auth).to receive(:start).with(['teams'], anything)
      cmd = described_class.new([], {})
      cmd.microsoft
    end
  end

  describe '#disconnect' do
    it 'rejects unknown providers' do
      expect { described_class.new.invoke(:disconnect, ['unknown']) }.to output(/Unknown provider/).to_stdout
    end

    it 'accepts known providers' do
      expect { described_class.new.invoke(:disconnect, ['microsoft']) }.to output(/Disconnected/).to_stdout
    end
  end
end
