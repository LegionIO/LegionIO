# frozen_string_literal: true

require_relative 'api_spec_helper'
require 'legion/identity/process'
require 'legion/extensions/helpers/lex'
require 'legion/extensions/helpers/llm'
require 'legion/extensions/helpers/knowledge'
require 'legion/extensions/knowledge/settings'
require 'legion/extensions/knowledge/runners/ingest'
require 'legion/extensions/knowledge/runners/query'
require 'legion/extensions/knowledge/runners/maintenance'

RSpec.describe 'Knowledge API' do
  include Rack::Test::Methods

  def app = Legion::API

  let(:owner) { Legion::Identity::Request.new(principal_id: 'system:reader', canonical_name: 'reader', kind: :human, source: :system) }
  let(:owner_env) { { 'CONTENT_TYPE' => 'application/json', 'legion.principal' => owner } }

  before(:all) { ApiSpecSetup.configure_settings }

  before do
    allow(Legion::Identity::Process).to receive_messages(db_principal_id: 42, canonical_name: 'reader', kind: :human, source: :system)
  end

  context 'with configured Knowledge limits' do
    around do |example|
      policy = Legion::Extensions::Knowledge.default_settings
      policy[:query][:top_k] = 13
      policy[:maintenance][:quality_report_limit] = 7
      Legion::Settings.with_overlay(extensions: { knowledge: policy }) { example.run }
    end

    %i[query retrieve].each do |operation|
      it "lets #{operation} resolve an absent or null top_k and honors an explicit value" do
        apollo = stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
        allow(apollo).to receive(:retrieve_relevant).and_return(success: true, entries: [])

        [{}, { top_k: nil }, { top_k: 3 }].each do |options|
          input = { question: 'Seasonal schedule?', synthesize: false, **options }
          post "/api/knowledge/#{operation}", Legion::JSON.dump(input), owner_env
          expect(Legion::JSON.load(last_response.body).dig(:data, :success)).to be(true)
        end

        expect(apollo).to have_received(:retrieve_relevant).with(hash_including(requesting_principal_id: 42, limit: 13)).twice
        expect(apollo).to have_received(:retrieve_relevant).with(hash_including(requesting_principal_id: 42, limit: 3)).once
      end
    end

    it 'lets the maintenance runner choose the report limit for each quality category' do
      database = Sequel.mock
      allow(Legion::Data).to receive(:connected?).and_return(true)
      stub_const('Legion::Data::Model::Apollo::Entry', Class.new(Sequel::Model(database)) { set_dataset :samples })
      stub_const('Legion::Data::Model::Apollo::AccessLog', Class.new(Sequel::Model(database)) { set_dataset :queries })

      [[{}, 7], [{ limit: nil }, 7], [{ limit: 4 }, 4]].each do |payload, expected|
        post '/api/knowledge/quality', Legion::JSON.dump(payload), owner_env
        expect(Legion::JSON.load(last_response.body).dig(:data, :success)).to be(true)
        expect(database.sqls.count { |statement| statement.end_with?("LIMIT #{expected}") }).to eq(3)
      end
    end
  end

  %i[query retrieve].each do |operation|
    describe "POST /api/knowledge/#{operation}" do
      let(:query) { stub_const('Legion::Extensions::Knowledge::Runners::Query', Module.new) }
      let(:receipts) { stub_const('Legion::Extensions::Knowledge::Helpers::CorpusReceipts', Class.new) }
      let(:input) { { question: 'Seasonal schedule?', request_identity: { principal_id: 'other' } } }

      it 'passes exact validated filenames, ranking and the authenticated owner to Knowledge' do
        labels = ['Garden Notes.md', 'West, spring.md']
        expected = { question: input[:question], request_identity: equal(owner), top_k: 2, source_labels: labels }
        expected[:synthesize] = false if operation == :query
        expect(receipts).to receive(:labels?).with(values: labels).and_return(true)
        expect(query).to receive(operation).with(**expected).and_return(success: true, sources: [])

        body = input.merge(top_k: 2, synthesize: false, source_labels: labels, principal_id: 7)
        post "/api/knowledge/#{operation}", Legion::JSON.dump(body), owner_env
        expect(last_response.status).to eq(200)
        expect(Legion::JSON.load(last_response.body)[:data]).to eq(success: true, sources: [])
      end

      it 'refuses invalid filters without dropping null, empty or rejected values' do
        expect(query).not_to receive(operation)
        [nil, [], ['../notes.md'], %w[one.md two.md]].each do |labels|
          expect(receipts).to receive(:labels?).with(values: labels).and_return(false)
          post "/api/knowledge/#{operation}", Legion::JSON.dump(input.merge(source_labels: labels)), owner_env
          expect(last_response.status).to eq(400)
          expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('invalid_source_labels')
        end
      end

      it 'rejects a scoped request on older Knowledge but preserves the unfiltered call' do
        receipts
        expected = { question: input[:question], request_identity: equal(owner), top_k: nil }
        expected[:synthesize] = true if operation == :query
        expect(query).to receive(operation).with(**expected).once.and_return(success: true)

        post "/api/knowledge/#{operation}", Legion::JSON.dump(input.merge(source_labels: ['notes.md'])), owner_env
        expect(last_response.status).to eq(503)
        expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('source_labels_unavailable')
        post "/api/knowledge/#{operation}", Legion::JSON.dump(input), owner_env
        expect(last_response.status).to eq(200)
      end

      it 'passes the identical server-resolved request object and ignores body identity' do
        person = Legion::Identity::Request.new(principal_id: 'system:reader', canonical_name: 'reader', kind: :human)
        expect(query).to receive(operation).with(hash_including(request_identity: equal(person), question: input[:question])).and_return(success: true)
        post "/api/knowledge/#{operation}", Legion::JSON.dump(input), 'CONTENT_TYPE' => 'application/json', 'legion.principal' => person
        expect(last_response.status).to eq(200)
      end

      it 'passes explicit absence so a request cannot fall back to standalone ownership' do
        expect(query).to receive(operation).with(hash_including(request_identity: nil)).and_return(success: false, error: 'identity_required')
        post "/api/knowledge/#{operation}", Legion::JSON.dump(input), 'CONTENT_TYPE' => 'application/json'
        expect(Legion::JSON.load(last_response.body)[:data]).to eq(success: false, error: 'identity_required')
      end
    end
  end

  it 'rejects absent, machine and cross-owner identities before checking a path' do
    path = 'private-selection'
    allow(File).to receive(:directory?).and_call_original
    expect(File).not_to receive(:directory?).with(path)
    expect(Legion::Extensions::Knowledge::Runners::Ingest).not_to receive(:ingest_file)
    expect(Legion::Extensions::Knowledge::Runners::Ingest).not_to receive(:ingest_corpus)
    other = Legion::Identity::Request.new(principal_id: 'system:other', canonical_name: 'other', kind: :human, source: :system)
    service = Legion::Identity::Request.new(principal_id: 'system:reader', canonical_name: 'reader', kind: :service, source: :system)
    [nil, service, other, { principal_id: 'system:reader' }].each do |request|
      post '/api/knowledge/ingest', Legion::JSON.dump({ path: path, request_identity: owner.identity_hash }), owner_env.merge('legion.principal' => request)
      expect(last_response.status).to eq(403)
      expect(last_response.body).not_to include(path)
    end
  end

  it 'passes the calling identity for inline content without treating it as a process file' do
    input = { content: 'A synthetic note', request_identity: { principal_id: 'other' } }
    expect(Legion::Extensions::Knowledge::Runners::Ingest).to receive(:ingest_content)
      .with(content: input[:content], source_type: :text, metadata: { tags: [] }, request_identity: equal(owner)).and_return(success: true)
    post '/api/knowledge/ingest', Legion::JSON.dump(input), owner_env
    expect(last_response.status).to eq(200)
  end

  {
    health: :health, maintain: :cleanup_orphans, quality: :quality_report
  }.each do |path, operation|
    it "forwards the verified request on #{path}" do
      runner = stub_const('Legion::Extensions::Knowledge::Runners::Maintenance', Module.new)
      expect(runner).to receive(operation).with(hash_including(request_identity: equal(owner))).and_return(success: true)
      post "/api/knowledge/#{path}", Legion::JSON.dump({ path: 'sample', user: 'other' }), owner_env
      expect(last_response.status).to eq(200)
    end
  end

  [
    [:get, '/api/knowledge/monitors', :list_monitors],
    [:get, '/api/extensions/knowledge/runners/monitors/list', :list_monitors],
    [:delete, '/api/extensions/knowledge/runners/monitors/delete', :remove_monitor],
    [:delete, '/api/lex/knowledge/monitors', :remove_monitor],
    [:get, '/api/knowledge/monitors/status', :monitor_status]
  ].each do |verb, path, operation|
    it "does not fall back to the daemon when #{verb} #{path} lacks an identity" do
      runner = stub_const('Legion::Extensions::Knowledge::Runners::Monitor', Module.new)
      expect(runner).to receive(operation).with(hash_including(request_identity: nil)).and_return({ success: false, error: 'identity_required' })
      public_send(verb, path, verb == :get ? {} : Legion::JSON.dump({ path: 'sample' }), 'CONTENT_TYPE' => 'application/json')
      expect(Legion::JSON.load(last_response.body).dig(:data, :error)).to eq('identity_required')
    end
  end

  %w[/api/knowledge/monitors /api/extensions/knowledge/runners/monitors/create /api/lex/knowledge/monitors].each do |path|
    it "reserves 201 for a created monitor and checks the caller on #{path}" do
      runner = stub_const('Legion::Extensions::Knowledge::Runners::Monitor', Module.new)
      input = Legion::JSON.dump({ path: 'sample', request_identity: owner.identity_hash })
      expect(runner).to receive(:add_monitor).with(hash_including(request_identity: nil)).and_return(success: false, error: 'identity_required')
      post path, input, 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(403)
      expect(Legion::JSON.load(last_response.body).dig(:error, :code)).to eq('identity_required')
      expect(runner).to receive(:add_monitor).with(hash_including(request_identity: equal(owner))).twice
                                             .and_return({ success: false, error: 'already registered' }, { success: true })
      post path, input, owner_env
      expect(last_response.status).to eq(422)
      post path, input, owner_env
      expect(last_response.status).to eq(201)
    end
  end

  describe 'POST /api/knowledge/ingest' do
    let(:tmpfile) do
      path = File.join(Dir.mktmpdir, 'test.md')
      File.write(path, '# Test content')
      path
    end
    let(:tmpdir) { Dir.mktmpdir('knowledge-test') }

    after do
      FileUtils.rm_rf(File.dirname(tmpfile)) if File.exist?(tmpfile)
      FileUtils.rm_rf(tmpdir) if File.directory?(tmpdir)
    end

    it 'dispatches a file path with the authenticated process owner and force flag' do
      expect(Legion::Extensions::Knowledge::Runners::Ingest)
        .to receive(:ingest_file)
        .with(file_path: tmpfile, force: false, request_identity: equal(owner))
        .and_return(success: true, chunks_created: 1)

      post '/api/knowledge/ingest',
           Legion::JSON.dump({ path: tmpfile, force: false }),
           owner_env

      expect(last_response.status).to eq(200)
    end

    it 'does not forward :dry_run to ingest_file even when present in the body' do
      expect(Legion::Extensions::Knowledge::Runners::Ingest)
        .to receive(:ingest_file)
        .with(hash_excluding(:dry_run))
        .and_return(success: true, chunks_created: 1)

      post '/api/knowledge/ingest',
           Legion::JSON.dump({ path: tmpfile, force: false, dry_run: true }),
           owner_env

      expect(last_response.status).to eq(200)
    end

    it 'dispatches a directory path to ingest_corpus with :dry_run honored' do
      expect(Legion::Extensions::Knowledge::Runners::Ingest)
        .to receive(:ingest_corpus)
        .with(path: tmpdir, force: false, dry_run: true, request_identity: equal(owner))
        .and_return(success: true, files_scanned: 0)

      post '/api/knowledge/ingest',
           Legion::JSON.dump({ path: tmpdir, force: false, dry_run: true }),
           owner_env

      expect(last_response.status).to eq(200)
    end

    it 'returns 400 when neither :content nor :path is supplied' do
      post '/api/knowledge/ingest',
           Legion::JSON.dump({ force: false }),
           owner_env

      expect(last_response.status).to eq(400)
      body = Legion::JSON.load(last_response.body)
      expect(body[:error][:code]).to eq('missing_param')
    end
  end

  describe 'POST /api/knowledge/status' do
    let(:tmpdir) { Dir.mktmpdir('knowledge-status-test') }

    around do |example|
      loader = Legion::Settings.loader
      original_knowledge = loader.settings[:knowledge]
      original_env = ENV.fetch('LEGION_CORPUS_PATH', nil)
      loader.settings[:knowledge] = {}
      ENV.delete('LEGION_CORPUS_PATH')
      example.run
    ensure
      loader.settings[:knowledge] = original_knowledge
      if original_env.nil?
        ENV.delete('LEGION_CORPUS_PATH')
      else
        ENV['LEGION_CORPUS_PATH'] = original_env
      end
      FileUtils.rm_rf(tmpdir) if File.directory?(tmpdir)
    end

    it 'returns 400 when body path, knowledge.default_corpus_path, and LEGION_CORPUS_PATH are all unset' do
      post '/api/knowledge/status',
           Legion::JSON.dump({}),
           owner_env

      expect(last_response.status).to eq(400)
      body = Legion::JSON.load(last_response.body)
      expect(body[:error][:code]).to eq('missing_param')
    end

    it 'does NOT default to the daemon cwd (Dir.pwd) when no path source is configured' do
      expect(Legion::Extensions::Knowledge::Runners::Ingest).not_to receive(:scan_corpus)

      post '/api/knowledge/status',
           Legion::JSON.dump({}),
           owner_env

      expect(last_response.status).to eq(400)
    end

    it 'uses the extension corpus path before legacy settings and still honors the request path' do
      Legion::Settings.loader.settings[:knowledge] = { default_corpus_path: 'legacy' }
      ENV['LEGION_CORPUS_PATH'] = 'environment'
      runner = Legion::Extensions::Knowledge::Runners::Ingest
      expect(runner).to receive(:scan_corpus).with(path: 'configured', request_identity: equal(owner)).ordered.and_return(success: true)
      expect(runner).to receive(:scan_corpus).with(path: 'explicit', request_identity: equal(owner)).ordered.and_return(success: true)

      Legion::Settings.with_overlay(extensions: { knowledge: { corpus_path: 'configured' } }) do
        [{}, { path: 'explicit' }].each do |body|
          post '/api/knowledge/status', Legion::JSON.dump(body), owner_env
          expect(last_response.status).to eq(200)
        end
      end
    end

    it 'uses knowledge.default_corpus_path when set and body has no path' do
      Legion::Settings.loader.settings[:knowledge] = { default_corpus_path: tmpdir }

      expect(Legion::Extensions::Knowledge::Runners::Ingest)
        .to receive(:scan_corpus)
        .with(path: tmpdir, request_identity: equal(owner))
        .and_return(success: true, path: tmpdir, file_count: 0, total_bytes: 0)

      post '/api/knowledge/status',
           Legion::JSON.dump({}),
           owner_env

      expect(last_response.status).to eq(200)
    end

    it 'uses LEGION_CORPUS_PATH env var when knowledge.default_corpus_path is not set' do
      ENV['LEGION_CORPUS_PATH'] = tmpdir

      expect(Legion::Extensions::Knowledge::Runners::Ingest)
        .to receive(:scan_corpus)
        .with(path: tmpdir, request_identity: equal(owner))
        .and_return(success: true, path: tmpdir, file_count: 0, total_bytes: 0)

      post '/api/knowledge/status',
           Legion::JSON.dump({}),
           owner_env

      expect(last_response.status).to eq(200)
    end

    it 'prefers an explicit body[:path] over knowledge.default_corpus_path and LEGION_CORPUS_PATH' do
      Legion::Settings.loader.settings[:knowledge] = { default_corpus_path: '/settings/path' }
      ENV['LEGION_CORPUS_PATH'] = '/env/path'

      expect(Legion::Extensions::Knowledge::Runners::Ingest)
        .to receive(:scan_corpus)
        .with(path: tmpdir, request_identity: equal(owner))
        .and_return(success: true, path: tmpdir, file_count: 0, total_bytes: 0)

      post '/api/knowledge/status',
           Legion::JSON.dump({ path: tmpdir }),
           owner_env

      expect(last_response.status).to eq(200)
    end

    it 'prefers knowledge.default_corpus_path over LEGION_CORPUS_PATH' do
      Legion::Settings.loader.settings[:knowledge] = { default_corpus_path: tmpdir }
      ENV['LEGION_CORPUS_PATH'] = '/env/path'

      expect(Legion::Extensions::Knowledge::Runners::Ingest)
        .to receive(:scan_corpus)
        .with(path: tmpdir, request_identity: equal(owner))
        .and_return(success: true, path: tmpdir, file_count: 0, total_bytes: 0)

      post '/api/knowledge/status',
           Legion::JSON.dump({}),
           owner_env

      expect(last_response.status).to eq(200)
    end
  end
end
