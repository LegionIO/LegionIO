# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'sequel'
require 'tmpdir'
require 'legion/cli/coldstart_command'
require 'legion/extensions/coldstart'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/apollo/local/reference'

RSpec.describe Legion::CLI::Coldstart do
  let(:file) { File.join(@directory, 'CLAUDE.md') }
  let(:settings) { File.join(@directory, 'settings') }
  let(:content) { "## Architecture\n\n- Check the seasonal irrigation calendar.\n" }
  let(:http) { instance_double(Net::HTTP) }
  let(:context) { { agent_id: 'orchard', owner: 'a' * 64, scope: 'b' * 64 } }
  let(:selector) { context.slice(:agent_id, :scope) }
  let(:sources) { Legion::Extensions::Knowledge::Helpers::ApprovedSources }

  around do |example|
    Dir.mktmpdir('cli-approval-', File.expand_path('../../../tmp', __dir__)) do |dir|
      @directory = dir
      File.write(File.join(dir, '.legionio.env'), '')
      example.run
    end
  end

  before do
    File.write(file, content)
    allow(Legion::Settings::Loader).to receive(:default_directories).and_return([settings])
    allow(Legion::CLI::Connection).to receive(:ensure_settings).with(resolve_secrets: false)
    extensions = { knowledge: Legion::Extensions::Knowledge.default_settings, coldstart: Legion::Extensions::Coldstart.default_settings }
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(extensions)
    allow(Net::HTTP).to receive(:new).with('127.0.0.1', 4567, nil).and_return(http)
    allow(http).to receive(:use_ssl=)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
  end

  def invoke(*args)
    original = $stdout
    $stdout = StringIO.new
    described_class.start([*args, '--no-color'])
    $stdout.string
  ensure
    $stdout = original
  end

  describe 'local previews' do
    after do
      expect(Net::HTTP).not_to have_received(:new)
      expect(Legion::CLI::Connection).not_to have_received(:ensure_settings)
      expect(File).not_to exist(settings)
    end

    it 'prints only JSON to stdout in a fresh CLI process, including on a rejected request' do
      env = { 'HOME' => @directory, 'TMPDIR' => @directory, 'LEGION_SETTINGS_DIRS' => settings, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      executable = File.expand_path('../../../exe/legionio', __dir__)
      [['preview', file], ['ingest']].each do |args|
        out, err, status = Open3.capture3(env, RbConfig.ruby, executable, 'coldstart', *args, '--json', chdir: @directory)
        expect(out.lines.size).to eq(1)
        expect(err).not_to include(content, file)
        body = Legion::JSON.load(out)
        if args.length == 2
          expect(status).to be_success
          expect(body).to include(traces_parsed: 1, traces_stored: 0)
        else
          expect(status.exitstatus).to eq(1)
          expect(body).to include(error: true)
        end
      end
    end

    it 'requires a path even when a previewable file is present in the working directory' do
      expect(Dir).not_to receive(:each_child)
      expect { invoke('ingest') }.to raise_error(SystemExit)
      expect { invoke('preview') }.to raise_error(SystemExit)
    end

    it 'reports the local file, parsed count, type and zero stored traces for a preview' do
      output = invoke('preview', file)
      expect(output).to include('Local preview of CLAUDE.md', 'Trace Types', 'semantic')
      expect(output).to match(/Traces Parsed\s*: 1/)
      expect(output).to match(/Traces Stored\s*: 0/)
    end

    it 'uses the native parser for the dry run and preview commands with no shared write' do
      %w[ingest preview].each do |command|
        args = command == 'ingest' ? ['--dry-run'] : []
        data = Legion::JSON.load(invoke(command, file, '--json', *args))
        expect(data).to include(traces_parsed: 1, traces_stored: 0)
        expect(data[:traces].first).to include(origin: 'imprint', trace_type: 'semantic')
      end
    end

    it 'previews only matching files inside an explicitly selected directory' do
      File.write(File.join(@directory, 'ignored.md'), content)
      output = invoke('ingest', @directory, '--dry-run')
      expect(output).to include('Directory preview', 'CLAUDE.md')
      expect(output).to match(/Files Found\s+: 1/)
      expect(output).not_to include('ignored.md')
      custom = invoke('ingest', @directory, '--dry-run', '--pattern', 'ignored.md')
      expect(custom).to include('ignored.md')
      expect(custom).not_to include('CLAUDE.md')
    end

    it 'fails on absent files and unusable input' do
      expect { invoke('ingest', File.join(@directory, 'absent.md'), '--dry-run') }.to raise_error(SystemExit)
      File.write(file, "\x00")
      expect { invoke('preview', file) }.to raise_error(SystemExit)
    end

    it 'rejects ambiguous actions without resolving anyone or approving a directory' do
      [%w[--approve --dry-run], %w[--approve --revoke], %w[--revoke --dry-run], [file, '--approve']].each do |args|
        expect { invoke('ingest', file, *args) }.to raise_error(SystemExit)
      end
    end

    it 'never selects storage for either explicit preview command' do
      reader = Legion::Extensions::Coldstart::Ingest.new
      allow(Legion::Extensions::Coldstart::Ingest).to receive(:new).and_return(reader)
      expect(reader).not_to receive(:ingest_file)
      expect(reader).to receive(:ingest_directory).with(dir_path: @directory, store_traces: false).twice.and_call_original

      invoke('preview', file)
      invoke('ingest', file, '--dry-run')
      invoke('preview', @directory)
      invoke('ingest', @directory, '--dry-run')
    end
  end

  describe 'explicit local ingestion' do
    let(:reader) { instance_double(Legion::Extensions::Coldstart::Ingest) }

    before do
      allow(Legion::Extensions::Coldstart::Ingest).to receive(:new).and_return(reader)
    end

    after do
      expect(Net::HTTP).not_to have_received(:new)
      expect(Legion::CLI::Connection).to have_received(:ensure_settings).with(resolve_secrets: false).once
      expect(File).not_to exist(settings)
    end

    it 'delegates an explicit file to the instance writer and reports its actual counts' do
      expect(reader).to receive(:ingest_file).with(file_path: file, store_traces: true).and_return(
        success: true, file: file, file_type: :claude, traces_parsed: 3, traces_stored: 3, traces: []
      )
      output = invoke('ingest', file)
      expect(output).to include('Local ingestion of CLAUDE.md')
      expect(output).to match(/Traces Parsed\s*: 3/)
      expect(output).to match(/Traces Stored\s*: 3/)
    end

    it 'preserves explicit directory patterns and the owner result without a daemon request' do
      expect(reader).to receive(:ingest_directory).with(dir_path: @directory, pattern: 'selected.md', store_traces: true).and_return(
        success: true, directory: @directory, files_found: 2, total_parsed: 4, total_stored: 4, files: []
      )
      data = Legion::JSON.load(invoke('ingest', @directory, '--pattern', 'selected.md', '--json'))
      expect(data).to include(success: true, files_found: 2, total_parsed: 4, total_stored: 4)
    end

    it 'reports a refused local seed without falling back to preview or shared storage' do
      expect(reader).to receive(:ingest_file).with(file_path: file, store_traces: true).and_return(
        success: false, error: :invalid_scope, traces_parsed: 0, traces_stored: 0, traces: []
      )
      expect(reader).not_to receive(:preview_ingest)
      expect { invoke('ingest', file, '--json') }.to raise_error(SystemExit)
    end

    it 'rejects a missing explicit path without invoking the local writer' do
      expect(reader).not_to receive(:ingest_file)
      expect(reader).not_to receive(:ingest_directory)
      expect { invoke('ingest', File.join(@directory, 'absent.md')) }.to raise_error(SystemExit)
    end
  end

  describe 'native local storage' do
    it 'refuses an unconfigured agent without opening a default database' do
      database = File.join(@directory, 'unconfigured.db')
      FileUtils.mkdir_p(settings)
      File.write(File.join(settings, 'local.json'), Legion::JSON.dump({
                                                                        extensions: { agentic: { memory: { agent_id: 'default', trace_store: 'local' } } },
                                                                        data:       { local: { database: database, query_log: false } }
                                                                      }))
      env = { 'HOME' => @directory, 'TMPDIR' => @directory, 'LEGION_SETTINGS_DIRS' => settings, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      executable = File.expand_path('../../../exe/legionio', __dir__)

      output, errors, status = Open3.capture3(env, RbConfig.ruby, executable, 'coldstart', 'ingest', file, '--json', chdir: @directory)
      expect(status.exitstatus).to eq(1)
      expect(Legion::JSON.load(output)).to include(error: true)
      expect(errors).not_to include(content, file)
      expect(File).not_to exist(database)
    end

    it 'keeps preview storage-free and persists explicit ingestion in the configured local partition' do
      database = File.join(@directory, 'memory.db')
      FileUtils.mkdir_p(settings)
      File.write(File.join(settings, 'local.json'), Legion::JSON.dump({
                                                                        extensions: { agentic: { memory: { agent_id: 'orchard', trace_store: 'local' } } },
                                                                        data:       { local: { database: database, query_log: false } }
                                                                      }))
      env = { 'HOME' => @directory, 'TMPDIR' => @directory, 'LEGION_SETTINGS_DIRS' => settings, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      executable = File.expand_path('../../../exe/legionio', __dir__)

      preview, = Open3.capture3(env, RbConfig.ruby, executable, 'coldstart', 'preview', file, '--json', chdir: @directory)
      expect(Legion::JSON.load(preview)).to include(success: true, traces_parsed: 1, traces_stored: 0)
      expect(File).not_to exist(database)

      output, errors, status = Open3.capture3(env, RbConfig.ruby, executable, 'coldstart', 'ingest', file, '--json', chdir: @directory)
      expect(status).to be_success
      expect(errors).not_to include(content, file)
      expect(Legion::JSON.load(output)).to include(success: true, traces_parsed: 1, traces_stored: 1)
      db = Sequel.connect(adapter: :sqlite, database: database, readonly: true)
      expect(db[:memory_traces].all).to contain_exactly(include(partition_id: 'orchard', origin: 'imprint'))
      expect(db.table_exists?(:tasks)).to be(false)
    ensure
      db&.disconnect
    end
  end

  describe 'explicit owner decisions' do
    let(:calls) { [] }

    before do
      expect(Legion::Extensions::Coldstart::Ingest).not_to receive(:new)
      allow(http).to receive(:request) do |request|
        calls << request
        instance_double(Net::HTTPOK, code: '200', body: Legion::JSON.dump({ data: context }))
      end
    end

    it 'uses the project binding for both approval reads without uploading the file path' do
      reply = instance_double(Net::HTTPOK, code: '200', body: Legion::JSON.dump({ data: context }))
      allow(reply).to receive(:[]).with('X-Legion-Project').and_return('orchard')
      allow(http).to receive(:request) do |request|
        calls << request
        reply
      end

      invoke('ingest', file, '--approve', '--project', 'orchard')
      expect(calls.map(&:method)).to eq(%w[HEAD POST HEAD POST])
      expect(calls.map { |request| request['X-Legion-Project'] }.uniq).to eq(['orchard'])
      expect(calls.filter_map(&:body).uniq).to eq([Legion::JSON.dump({ approved: true })])
    end

    it 'binds one exact revision and revokes it before another decision without a reload' do
      expect(Legion::JSON.load(invoke('ingest', file, '--approve', '--json'))).to eq(approved: true, purpose: 'reference')
      expect(sources.current(**selector).map { |record| record.read(scope: selector[:scope]) }).to eq([content])
      expect(sources.current(**selector, scope: 'c' * 64)).to be_empty
      expect(sources.current(**selector, agent_id: 'other')).to be_empty
      expect(sources.current(**selector, purpose: :release_check)).to be_empty

      expect(Legion::JSON.load(invoke('ingest', file, '--revoke', '--json'))).to eq(approved: false, purpose: 'reference')
      expect(sources.current(**selector)).to be_empty
      expect(calls.map { |request| Legion::JSON.load(request.body) }).to eq([{ approved: true }, { approved: true }, { revoke: true }])
      expect(calls.map(&:path).uniq).to eq(['/api/coldstart/ingest'])
      expect(calls).to all(be_a(Net::HTTP::Post))
      expect(calls.map { |request| request['Authorization'] }).to eq([nil, nil, nil])
    end

    it 'retains the existing bearer header without uploading credentials or source metadata' do
      token = File.join(@directory, 'owner')
      File.write(token, 'header.payload.signature', perm: 0o600)
      output = invoke('ingest', file, '--approve', '--identity-token-file', token, '--tls')
      expect(http).to have_received(:use_ssl=).with(true).twice
      expect(calls.first['Authorization']).to eq('Bearer header.payload.signature')
      expect(Legion::JSON.load(calls.first.body)).to eq(approved: true)
      expect(output).not_to include(file, 'header.payload.signature', context[:scope], context[:owner], content)
    end

    it 'removes a late grant if the active identity changed while saving' do
      first = instance_double(Net::HTTPOK, code: '200', body: Legion::JSON.dump({ data: context }))
      changed = instance_double(Net::HTTPOK, code: '200', body: Legion::JSON.dump({ data: context.merge(owner: '0' * 64) }))
      allow(http).to receive(:request).and_return(first, changed)
      expect { invoke('ingest', file, '--approve') }.to raise_error(SystemExit)
      expect(sources.current(**selector)).to be_empty
    end

    it 'removes an unconfirmed grant if the second service request fails' do
      allow(http).to receive(:request).and_return(
        instance_double(Net::HTTPOK, code: '200', body: Legion::JSON.dump({ data: context })),
        instance_double(Net::HTTPUnauthorized, code: '401')
      )
      expect { invoke('ingest', file, '--approve') }.to raise_error(SystemExit)
      expect(sources.current(**selector)).to be_empty
    end

    it 'keeps unrelated owners intact across replacement and revocation' do
      invoke('ingest', file, '--approve')
      first = selector.dup
      context.merge!(owner: 'd' * 64, scope: 'e' * 64)
      second = context.slice(:agent_id, :scope)
      expect { invoke('ingest', file, '--revoke') }.to raise_error(SystemExit)
      invoke('ingest', file, '--approve')
      expect(sources.current(**first).size).to eq(1)
      expect(sources.current(**second).size).to eq(1)

      context[:scope] = 'f' * 64
      expect { invoke('ingest', file, '--revoke') }.to raise_error(SystemExit)
      invoke('ingest', file, '--approve')
      third = context.slice(:agent_id, :scope)
      context[:scope] = second[:scope]
      invoke('ingest', file, '--revoke')
      expect(sources.current(**first).size).to eq(1)
      expect(sources.current(**second)).to be_empty
      expect(sources.current(**third).size).to eq(1)
    end

    it 'requires reapproval after a change and supports removal when the source disappears' do
      invoke('ingest', file, '--approve')
      File.write(file, 'A different file revision')
      expect(sources.current(**selector)).to be_empty
      invoke('ingest', file, '--approve')
      expect(sources.current(**selector).size).to eq(1)
      File.unlink(file)
      expect(invoke('ingest', file, '--revoke')).to include('Approval removed')
      expect { invoke('ingest', file, '--revoke') }.to raise_error(SystemExit)
    end

    it 'keeps typed release artifacts separate from reference material' do
      fixture = File.join(@directory, 'release.json')
      File.write(fixture, Legion::JSON.dump({ fields: ['season'] }))
      expect { invoke('ingest', fixture, '--approve') }.to raise_error(SystemExit)
      invoke('ingest', fixture, '--approve', '--purpose', 'release_check')
      expect(sources.current(**selector, purpose: :release_check).size).to eq(1)
      expect(sources.current(**selector)).to be_empty
      invoke('ingest', fixture, '--revoke', '--purpose', 'release_check')
      expect(sources.current(**selector, purpose: :release_check)).to be_empty
    end

    it 'refuses directories, stale deadlines, symlinks and malformed owner bindings' do
      link = File.join(@directory, 'link.md')
      File.symlink(file, link)
      [link, @directory].each { |path| expect { invoke('ingest', path, '--approve') }.to raise_error(SystemExit) }
      expect { invoke('ingest', file, '--approve', '--expires-at', '2001-01-01T00:00:00Z') }.to raise_error(SystemExit)
      context[:scope] = 'invalid'
      expect { invoke('ingest', file, '--approve') }.to raise_error(SystemExit)
      expect(File).not_to exist(settings)
    end

    it 'never falls back to a local grant on authentication failure or redirect' do
      %w[401 403 409 302].each do |code|
        allow(http).to receive(:request).and_return(instance_double(Net::HTTPResponse, code: code))
        expect { invoke('ingest', file, '--approve') }.to raise_error(SystemExit)
      end
      expect(File).not_to exist(settings)
    end
  end

  describe '#status' do
    before do
      allow(Legion::Extensions::Coldstart::Runners::Coldstart).to receive(:coldstart_progress).and_return(
        firmware_loaded: true, imprint_active: false, imprint_progress: 0.75, observation_count: 42,
        calibration_state: 'calibrated', current_layer: 'semantic'
      )
    end

    it 'labels standalone progress and points to the running service status' do
      expect(invoke('status')).to include('Cold Start Status (standalone process)', 'legionio ai gaia status --json', '75.0%', '42', 'calibrated')
      expect(Net::HTTP).not_to have_received(:new)
    end

    it 'outputs all available counts and the runtime in JSON' do
      expect(Legion::JSON.load(invoke('status', '--json'))).to include(runtime: 'standalone', firmware_loaded: true, observation_count: 42)
    end
  end
end
