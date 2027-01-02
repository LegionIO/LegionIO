# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'tempfile'
require 'stringio'
require 'thor'
require 'legion/cli/output'
require 'legion/cli'
require 'legion/cli/gaia_command'
require 'legion/llm/call/daemon_client'

RSpec.describe Legion::CLI::Gaia do
  let(:mock_http) { instance_double(Net::HTTP) }

  let(:gaia_data) do
    {
      mode:              'autonomous',
      started:           true,
      buffer_depth:      3,
      sessions:          2,
      extensions_loaded: 8,
      extensions_total:  10,
      wired_phases:      4,
      active_channels:   %w[alpha beta],
      phase_list:        %w[perception reasoning action reflection]
    }
  end

  let(:success_response) do
    response = instance_double(Net::HTTPOK)
    allow(response).to receive(:body).and_return(JSON.generate({ data: gaia_data }))
    response
  end

  before do
    allow(Net::HTTP).to receive(:new).and_return(mock_http)
    allow(mock_http).to receive(:open_timeout=)
    allow(mock_http).to receive(:read_timeout=)
  end

  it 'keeps project errors as a single JSON document in fresh CLI processes' do
    Dir.mktmpdir('gaia-cli-', File.expand_path('../../../tmp', __dir__)) do |dir|
      env = { 'HOME' => dir, 'TMPDIR' => dir, 'LEGION_SETTINGS_DIRS' => dir, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      [%w[legion gaia goals], %w[legionio ai gaia status]].each do |binary, *args|
        executable = File.expand_path("../../../exe/#{binary}", __dir__)
        output, _errors, result = Open3.capture3(env, RbConfig.ruby, executable, *args, '--project', 'invalid alias', '--json')
        expect(result.exitstatus).to eq(1)
        expect(output.lines.size).to eq(1)
        expect(Legion::JSON.load(output)).to include(error: true, message: 'Use the project name configured on the daemon')
      end
    end
  end

  describe 'personal agenda and feedback' do
    let(:goal) { { id: 'goal-1', status: 'active', content: 'Check rollback', evidence_ids: %w[ev1 ev2] } }
    let(:options) { ['--identity-token-file', token_path, '--no-color'] }
    let(:token_path) { @token_path }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: Legion::JSON.dump({ data: data })) }
    let(:data) do
      { available: true, observations: 4, goals: [goal], selected_goal: goal, preferences: { verbosity: 'concise' },
        decision: { reasons: ['You raised this recurring problem on 2 separate turns.'] },
        anticipations: [{ task: 'release_review', focus: 'sources', support: 3, opportunities: 4 }],
        preparations: [{ goal_id: 'goal-1', first_check: 'Read a new example with the old reader.' }] }
    end

    around do |example|
      Tempfile.create('gaia-token') do |file|
        file.write("header.payload.signature\n")
        file.flush
        @token_path = file.path
        example.run
      end
    end

    before do
      allow(mock_http).to receive(:use_ssl=)
      allow(mock_http).to receive(:request).and_return(response)
    end

    describe 'named projects' do
      let(:binding_name) { 'orchard' }
      let(:list) { { scope: 'project', goals: [{ id: 'goal-1', kind: 'preparation', status: 'ready', stage: 'feedback' }], count: 1 } }

      before { allow(response).to receive(:[]).with('X-Legion-Project').and_return(binding_name) }

      it 'lists only the selected scope and sends the alias separately from the query' do
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: list }))
        args = %w[goals --project orchard --no-color]
        expect { described_class.start(args.dup) }.to output(/project goals.*goal-1.*ready.*feedback/m).to_stdout
        expect { described_class.start([*args, '--json']) }.to output("#{Legion::JSON.dump(list)}\n").to_stdout
        expect(mock_http).to have_received(:request).twice do |request|
          expect(request.path).to eq('/api/gaia/goals')
          expect(request['X-Legion-Project']).to eq(binding_name)
          expect(request.body).to be_nil
        end
      end

      it 'requires scope confirmation before presenting goal details from an older daemon' do
        allow(response).to receive(:[]).with('X-Legion-Project').and_return(nil)
        expect { described_class.start(%w[mind --project orchard --json]) }.to raise_error(SystemExit)
      end

      it 'confirms the project before posting feedback with the same identity and no selector in the body' do
        requests = []
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true } }))
        allow(mock_http).to receive(:request) do |req|
          requests << req
          response
        end
        args = ['feedback', 'goal-1', 'retry', *options, '--evidence-id', 'change-1', '--project', binding_name]
        expect { described_class.start(args) }.to output(/Recorded retry/).to_stdout
        expect(requests.map(&:method)).to eq(%w[HEAD POST])
        expect(requests.map(&:path)).to eq(['/api/gaia/status', '/api/gaia/goals/goal-1/feedback'])
        expect(requests.map { |req| req['X-Legion-Project'] }.uniq).to eq([binding_name])
        expect(requests.map { |req| req['Authorization'] }.uniq).to eq(['Bearer header.payload.signature'])
        expect(Legion::JSON.load(requests.last.body)).to eq(outcome: 'retry', evidence_id: 'change-1')
      end

      it 'does not send feedback if the old server ignores the project header' do
        allow(response).to receive(:[]).with('X-Legion-Project').and_return(nil)
        expect { described_class.start(%w[feedback goal-1 retry --project orchard]) }.to raise_error(SystemExit)
        expect(mock_http).to(have_received(:request).once { |req| expect(req.method).to eq('HEAD') })
      end
    end

    it 'lets the server resolve the owner without a token file' do
      expect(Legion::CLI::Connection).not_to receive(:identity_token)
      expect { described_class.start(%w[mind --no-color]) }.to output(/Check rollback/).to_stdout
      expect(mock_http).to have_received(:request) do |request|
        expect(request.path).to eq('/api/gaia/mind')
        expect(request['Authorization']).to be_nil
      end
    end

    it 'uses an explicit token without printing it in the result' do
      expect { described_class.start(['mind', *options]) }
        .to output(/Check rollback.*Evidence.*2.*Why.*separate turns.*sources.*3 of 4.*Read a new example/m).to_stdout
      expect(mock_http).to have_received(:request) do |request|
        expect(request).to be_a(Net::HTTP::Get)
        expect(request.path).to eq('/api/gaia/mind')
        expect(request['Authorization']).to eq('Bearer header.payload.signature')
        expect(request.body).to be_nil
      end
    end

    it 'returns the owner response verbatim in JSON mode' do
      expect { described_class.start(['mind', '--json', *options]) }.to output("#{Legion::JSON.dump(data)}\n").to_stdout
    end

    it 'shows the last dream outcome, next boundary and pending work without exposing internal fields' do
      activity = {
        dream: { last_outcome: 'reviewed', last_attempt_at: '2026-12-21T18:30:00Z', next_due_at: '2026-12-21T19:30:00Z',
                 status: 'waiting', reason: 'unchanged_evidence', raw: 'private detail' },
        work:  { status: 'eligible', reason: 'release_check', active_goals: 2, pending_measurements: 1, id: 'private detail' }
      }
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: data.merge(activity: activity) }))
      expected = /\A(?!.*private detail).*Last dream review.*reviewed.*18:30:00Z.*Next review.*waiting.*unchanged evidence.*19:30:00Z.*Work.*release check/m
      expect { described_class.start(['mind', *options]) }.to output(expected).to_stdout
      expect(mock_http).to have_received(:request).once
    end

    it 'shows the outstanding learning question separately from active work without executing it' do
      goal = { method: 'clarification', objective: 'Aclarar la preparación', question: "¿Cómo preparas el ensayo?\e[0m",
               countercheck: 'Comparar con otro ensayo', status: 'prepared', next_action: 'ask_on_relevant_turn',
               evidence_count: 1, concept_id: 'internal-id' }
      report = data.merge(activity: { learning_goal: goal })
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: report }))
      expected = /\A(?!.*(?:\e|internal-id)).*Learning goal.*Aclarar.*Question.*¿Cómo.*Countercheck.*Comparar.*prepared.*ask on relevant turn.*Observations.*1/m
      expect { described_class.start(['mind', *options]) }.to output(expected).to_stdout
      expect(mock_http).to have_received(:request).once
    end

    it 'distinguishes project activity from standing goals and keeps machine-readable data unchanged' do
      report = data.merge(
        scopes:   { goals: 'standing', decision: 'standing', activity: 'current_project' },
        activity: {
          dream: { status: 'waiting', reason: 'idle_threshold', last_attempt_at: nil, last_outcome: nil },
          work:  { status: 'waiting', reason: 'backoff', active_goals: 2, pending_measurements: 1, focus: 'upgrade', method: 'contract_diff' }
        }
      )
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: report }))
      expected = /standing goals.*Check rollback.*Current project activity.*None yet.*idle threshold.*Active goals\s*:\s*2.*Pending measurements.*1/m
      expect { described_class.start(['mind', *options]) }.to output(expected).to_stdout
      expect { described_class.start(['mind', *options]) }.to output(/Selected check.*upgrade · contract diff/).to_stdout
      expect { described_class.start(['mind', '--json', *options]) }.to output("#{Legion::JSON.dump(report)}\n").to_stdout
    end

    it 'keeps older reports unchanged when no activity is available' do
      expect { described_class.start(['mind', *options]) }.to output(/\A(?!.*(?:Activity|Last dream review)).*Check rollback/m).to_stdout
    end

    it 'cleans control characters and does not echo unknown work fields' do
      report = data.merge(activity: { work: { status: 'waiting', reason: "provider_unavailable\e[0m", debug: 'private detail' } })
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: report }))
      expect { described_class.start(['mind', *options]) }.to output(/\A(?!.*(?:\e|private detail)).*Work.*provider unavailable/m).to_stdout
    end

    it 'shows the interpretation status and fallback counts without leaking raw controls or other fields' do
      summary = { status: 'offline', reason: "model_unavailable\e[0m", interpreted: 2, fallback: 3, debug: 'private-input' }
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: data.merge(understanding: summary) }))
      expect { described_class.start(['mind', *options]) }
        .to output(/\A(?!.*(?:\e|private-input)).*Understanding.*offline.*model_unavailable.*2 interpreted.*3 fallback/m).to_stdout
    end

    it 'distinguishes an incomplete semantic review from successful interpretation' do
      summary = { status: 'partial', reason: 'invalid_output', interpreted: 1, fallback: 2 }
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: data.merge(understanding: summary) }))
      expect { described_class.start(['mind', *options]) }.to output(/partial review.*invalid_output.*1 interpreted.*2 fallback/).to_stdout
    end

    it 'keeps a malformed personal response out of the visible CLI error and the raised cause' do
      allow(response).to receive(:body).and_return('{"private-response":')
      expect do
        expect { described_class.start(['mind', *options]) }.to raise_error(SystemExit) { |error| expect(error.cause).to be_nil }
      end.to output(/\A(?!.*private-response).*Invalid GAIA response/m).to_stdout
    end

    it 'does not forward private commands or send their arguments to the exception handler' do
      args = ['ai', 'gaia', 'mind', '--identity-token-file', 'private-filename']
      allow(Legion::CLI::Main).to receive(:normalize_help_args).and_raise(Legion::CLI::Error, 'private-detail')
      expect(Legion::CLI::ErrorForwarder).not_to receive(:forward_error)
      expect(Legion::CLI::Main).to receive(:handle_exception) do |failure, **context|
        expect(failure.cause).to be_nil
        expect(failure.message).to eq('Private command failed')
        expect(context).to include(level: :error, operation: :cli_start)
        expect(context.to_s).not_to include('private-filename', 'private-detail')
      end
      expect { expect { Legion::CLI::Main.start(args) }.to raise_error(SystemExit) }.to output(/Private command failed/).to_stdout
    end

    it 'propagates a private command programming error without its private message' do
      expect(Legion::CLI::ErrorForwarder).not_to receive(:forward_error)
      [NoMethodError, FrozenError, IndexError].each do |type|
        allow(Legion::CLI::Main).to receive(:normalize_help_args).and_raise(type, 'private-detail')
        expect { Legion::CLI::Main.start(%w[ai gaia mind]) }.to raise_error(type, /Private command failed/) do |error|
          expect(error.cause).to be_nil
          expect(error.message).not_to include('private-detail')
        end
      end
    end

    it 'honors JSON selected on both executable entry points' do
      args = ['gaia', 'mind', *options, '--json']
      expected = "#{Legion::JSON.dump(data)}\n"
      expect { Legion::CLI::Interactive.start(args.dup) }.to output(expected).to_stdout
      expect { Legion::CLI::Main.start(['ai', *args]) }.to output(expected).to_stdout
    end

    it 'blocks unencrypted non-loopback calls before reading a credential' do
      expect(Legion::CLI::Connection).not_to receive(:identity_token)
      expect(mock_http).not_to receive(:request)
      expect do
        expect { described_class.start(['mind', *options, '--host', 'other.example']) }.to raise_error(SystemExit)
      end.to output(/Use --tls/).to_stdout
    end

    it 'uses HTTPS without a proxy when requested' do
      expect { described_class.start(['mind', *options, '--tls', '--host', 'other.example']) }.to output(/GAIA/).to_stdout
      expect(Net::HTTP).to have_received(:new).with('other.example', 4567, nil)
      expect(mock_http).to have_received(:use_ssl=).with(true)
    end

    it 'does not forward credentials through redirects or print private error bodies' do
      allow(response).to receive(:code).and_return('302')
      expect do
        expect { described_class.start(['mind', *options]) }.to raise_error(SystemExit)
      end.to output(/\A(?!.*Check rollback).*HTTP 302/m).to_stdout
      expect(mock_http).to have_received(:request).once
    end

    it 'distinguishes missing authentication from insufficient permissions without exposing private errors' do
      allow(response).to receive(:code).and_return('401', '403')
      expect do
        2.times { expect { described_class.start(['mind', *options]) }.to raise_error(SystemExit) }
      end.to output(/\A(?!.*Check rollback).*authenticated human.*access denied.*permissions/m).to_stdout
    end

    it 'posts just an explicit outcome and a stable receipt, leaving the owner to the server' do
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true, goal: goal } }))
      expect do
        described_class.start(['feedback', 'goal-1', 'resolved', *options, '--evidence-id', 'ev3'])
      end.to output(/Recorded resolved.*goal-1.*ev3/).to_stdout
      expect(mock_http).to have_received(:request) do |request|
        expect(request).to be_a(Net::HTTP::Post)
        expect(request.path).to eq('/api/gaia/goals/goal-1/feedback')
        expect(Legion::JSON.load(request.body)).to eq(outcome: 'resolved', evidence_id: 'ev3')
      end
    end

    it 'rejects invalid references and unknown outcomes without dispatch' do
      expect(mock_http).not_to receive(:request)
      expect do
        expect { described_class.start(['feedback', '../other', 'resolved', *options]) }.to raise_error(SystemExit)
        expect { described_class.start(['feedback', 'goal-1', 'guess', *options]) }.to raise_error(SystemExit)
      end.to output(/Invalid goal.*Choose one/m).to_stdout
    end

    context 'when requesting a manual dream review' do
      let(:ack) { { requested: true, status: 'queued', reason: 'queued', next_due_at: nil } }
      let(:review) { { last_attempt_at: '2026-12-20T23:00:00.000000Z', last_outcome: 'reviewed' } }

      before do
        allow(Legion::LLM::Call::DaemonClient).to receive(:daemon_url).and_return('http://127.0.0.1:4567')
        allow(Legion::CLI::Connection).to receive(:ensure_settings).with(resolve_secrets: false)
      end

      def reply(data:, code: '200', **)
        instance_double(Net::HTTPResponse, code: code, body: Legion::JSON.dump({ data: data }))
      end

      def progress(dream:, **)
        reply(data: { activity: { dream: dream }, goals: ['private item'] })
      end

      def run_dream(*flags)
        Legion::CLI::Main.start(['dream', '--port', '4567', *flags])
      end

      context 'with --history' do
        let(:note) do
          { recorded_at: '2026-12-22T14:30:00.000000Z', source: 'llm', disposition: 'reviewed',
            categories: %w[observations questions], narrative: '¿Qué falta comprobar antes del ensayo?' }
        end

        it 'reads the current owner once and only reports the journal projection' do
          data = { available: true, reviews: 2, entries: [note] }
          incoming = data.merge(context_key: 'scope', entries: [note.merge(fingerprints: { private: 'unrelated' })])
          allow(mock_http).to receive(:request).and_return(reply(data: incoming))
          expect { run_dream('--history', '--json', *options) }.to output("#{Legion::JSON.dump({ data: data })}\n").to_stdout
          expect(mock_http).to have_received(:request).once do |request|
            expect([request.method, request.path, request.body]).to eq(['GET', '/api/gaia/dream', nil])
            expect(request['Authorization']).to eq('Bearer header.payload.signature')
          end
        end

        it 'prints the date and provenance while stripping terminal controls from narrative text' do
          entry = note.merge(narrative: "First line\nSecond\e[31mline\u202e.")
          allow(mock_http).to receive(:request).and_return(reply(data: { available: true, entries: [entry], reviews: 1 }))
          expect { run_dream('--history', '--no-color') }.to output(/14:30:00.000000Z.*llm.*reviewed.*First line\nSecond \[31mline \./m).to_stdout
        end

        it 'distinguishes an empty journal from an invalid response' do
          empty = { available: true, reviews: 2, entries: [] }
          invalid = empty.merge(entries: [note.merge(source: 'unrelated')])
          allow(mock_http).to receive(:request).and_return(reply(data: empty), reply(data: invalid))
          expect { run_dream('--history') }.to output(/No retained dream narration/).to_stdout
          expect { expect { run_dream('--history', '--json') }.to raise_error(SystemExit) }.to output(/Invalid GAIA dream entry/).to_stdout
        end

        it 'never requests a fresh review while reading history' do
          expect(mock_http).not_to receive(:request)
          expect { expect { run_dream('--history', '--wait', '--json') }.to raise_error(SystemExit) }.to output(/Choose either --history or --wait/).to_stdout
        end
      end

      it 'sends only an empty object through the authenticated owner client and reports acceptance' do
        allow(mock_http).to receive(:request).and_return(reply(data: ack.merge(extra: 'unrelated'), code: '202'))
        expect { run_dream('--json', '--host', 'other.example', '--tls', *options) }.to output("#{Legion::JSON.dump({ data: ack })}\n").to_stdout
        expect(Net::HTTP).to have_received(:new).with('other.example', 4567, nil)
        expect(mock_http).to have_received(:use_ssl=).with(true)
        expect(mock_http).to have_received(:request).once do |request|
          expect(request).to be_a(Net::HTTP::Post)
          expect(request.path).to eq('/api/gaia/dream')
          expect(request['Authorization']).to eq('Bearer header.payload.signature')
          expect(request['Content-Type']).to eq('application/json')
          expect(request.body).to eq('{}')
        end
      end

      it 'uses the same endpoint for slash commands and leaves owner selection to the server' do
        allow(mock_http).to receive(:request).and_return(reply(data: ack, code: '202'))
        out = Legion::CLI::Output::Formatter.new(color: false)
        expect { Legion::CLI::Chat.new.send(:handle_slash_command, input: '/dream', out: out) }.to output(/queued.*legion gaia mind/).to_stdout
        expect(mock_http).to have_received(:request).once do |request|
          expect([request.method, request.path, request.body, request['Authorization']]).to eq(['POST', '/api/gaia/dream', '{}', nil])
        end
      end

      it 'reports the wait reason and next due time without scheduling another job' do
        waiting = ack.merge(requested: false, status: 'not_due', reason: 'idle_threshold', next_due_at: '2026-12-21T18:30:00.000000Z')
        allow(mock_http).to receive(:request).and_return(reply(data: waiting))
        expect { run_dream }.to output(/not due.*idle threshold.*18:30:00/).to_stdout
        expect(mock_http).to have_received(:request).once
      end

      it 'reports unavailable reviews with a nonzero exit' do
        %w[409 503].each do |code|
          unavailable = ack.merge(requested: false, status: 'unavailable', reason: code == '409' ? 'disabled' : 'rejected')
          allow(mock_http).to receive(:request).and_return(reply(data: unavailable, code: code))
          expect do
            expect { run_dream('--json') }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
          end.to output("#{Legion::JSON.dump({ data: unavailable })}\n").to_stdout
        end
      end

      it 'does not claim a review on malformed or inconsistent receipts' do
        allow(mock_http).to receive(:request).and_return(reply(data: ack), reply(data: ack.merge(requested: false), code: '202'))
        expect do
          2.times { expect { run_dream('--json') }.to raise_error(SystemExit) }
        end.to output(/Unexpected GAIA response.*Invalid GAIA review acknowledgment/m).to_stdout
      end

      it 'reports a timeout in the shell and keeps interactive chat running' do
        allow(mock_http).to receive(:request).and_raise(Net::ReadTimeout)
        expect do
          expect { run_dream('--json') }.to raise_error(SystemExit)
        end.to output(/Could not reach the configured GAIA API/).to_stdout
        out = Legion::CLI::Output::Formatter.new(json: true)
        expect { Legion::CLI::Chat.new.send(:handle_slash_command, input: '/dream', out: out) }
          .to output(/\A(?!.*queued).*Could not reach the configured GAIA API/).to_stdout
      end

      it 'keeps the authentication error visible without printing server details' do
        allow(mock_http).to receive(:request).and_return(reply(data: { reason: 'private reply' }, code: '401'))
        expect do
          expect { run_dream('--json') }.to raise_error(SystemExit)
        end.to output(/\A(?!.*private reply).*authenticated human/m).to_stdout
      end

      it 'waits only for a newer attempt from the same authenticated activity report' do
        newer = review.merge(last_attempt_at: '2026-12-21T19:30:00.000000Z', last_outcome: 'proposed')
        allow(mock_http).to receive(:request).and_return(progress(dream: review), reply(data: ack, code: '202'), progress(dream: newer))
        expected = Legion::JSON.dump({ data: ack.merge(review: newer) })
        expect { run_dream('--wait', '--json', *options) }.to output("#{expected}\n").to_stdout
        paths = []
        expect(mock_http).to have_received(:request).exactly(3).times do |request|
          expect(request['Authorization']).to eq('Bearer header.payload.signature')
          paths << [request.method, request.path]
        end
        expect(paths).to eq([%w[GET /api/gaia/mind], %w[POST /api/gaia/dream], %w[GET /api/gaia/mind]])
      end

      it 'ignores provisional deferral while the same review is queued or narrating' do
        pending = review.merge(last_attempt_at: '2026-12-21T19:30:00.000000Z', last_outcome: 'deferred')
        newer = pending.merge(last_attempt_at: '2026-12-21T19:30:00.000001Z', last_outcome: 'reviewed')
        responses = [
          progress(dream: review), reply(data: ack, code: '202'),
          progress(dream: pending.merge(status: 'waiting', reason: 'queued')),
          progress(dream: pending.merge(status: 'running', reason: 'narrating')),
          progress(dream: newer)
        ]
        allow(mock_http).to receive(:request).and_return(*responses)
        settings = { gaia: { channels: { cli: { review_wait_timeout: 1.0, review_poll_interval: 0.001 } } } }
        Legion::Settings.with_overlay(settings) do
          expect { run_dream('--wait') }.to output(/reviewed.*19:30:00.000001Z/).to_stdout
        end
        expect(mock_http).to have_received(:request).exactly(5).times
      end

      it 'rejects invalid configured wait limits before sending a request' do
        expect(mock_http).not_to receive(:request)
        [[0, 0.2], [1, 0], [1, 2]].each do |timeout, interval|
          policy = { review_wait_timeout: timeout, review_poll_interval: interval }
          Legion::Settings.with_overlay(gaia: { channels: { cli: policy } }) do
            expect do
              expect { run_dream('--wait', '--json') }.to raise_error(SystemExit)
            end.to output(/gaia.channels.cli/).to_stdout
          end
        end
      end

      it 'does not credit a previous attempt when the wait deadline passes' do
        settings = { gaia: { channels: { cli: { review_wait_timeout: 0.02, review_poll_interval: 0.02 } } } }
        older = review.merge(last_attempt_at: '2026-12-19T19:30:00.000000Z')
        allow(mock_http).to receive(:request).and_return(progress(dream: review), reply(data: ack, code: '202'), progress(dream: older))
        expect do
          Legion::Settings.with_overlay(settings) { expect { run_dream('--wait', '--json') }.to raise_error(SystemExit) }
        end.to output(/no new attempt was confirmed/).to_stdout
        expect(mock_http).to have_received(:request).exactly(3).times
      end
    end

    context 'with learned concepts' do
      let(:id) { '2' * 64 }
      let(:concept) do
        { id: id, kind: 'preference', scope: 'standing', topic: 'Revisión', value: 'Comparar las dos versiones',
          source: 'human', confidence: 0.82, tentative: true, evidence_count: 3 }
      end

      def with_stdin(content:, **)
        previous = $stdin
        $stdin = StringIO.new(content)
        yield
      ensure
        $stdin = previous
      end

      def expect_request(method:, path:, body: nil, **)
        expect(mock_http).to have_received(:request) do |request|
          expect(request.method).to eq(method)
          expect(request.path).to eq(path)
          expect(request['Authorization']).to eq('Bearer header.payload.signature')
          expect(request.body && Legion::JSON.load(request.body)).to eq(body)
        end
      end

      it 'lists tentative items and their IDs separately from a confirmed record' do
        known = concept.merge(id: 'a' * 64, tentative: false)
        payload = { concepts: [concept, known], count: 2, total: 4 }
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: payload }))
        expect { described_class.start(['concepts', '--limit', '2', *options]) }
          .to output(/2 of 4.*#{id}.*hypothesis.*Revisión.*preference/m).to_stdout
        expect_request(method: 'GET', path: '/api/gaia/concepts?limit=2')
      end

      it 'reads an exact item with a safe terminal rendering' do
        item = concept.merge(value: "日本語\e[2J\u202e")
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { concept: item } }))
        expect { described_class.start(['concept', id, *options]) }
          .to output(/\A(?!.*[\e\u202e]).*hypothesis.*日本語.*Evidence.*3/m).to_stdout
        expect_request(method: 'GET', path: "/api/gaia/concepts/#{id}")
      end

      it 'rejects a mismatched returned ID before exposing any fields' do
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { concept: concept.merge(id: '1' * 64) } }))
        expect do
          expect { described_class.start(['concept', id, '--json', *options]) }.to raise_error(SystemExit)
        end.to output(/\A(?!.*Revisión).*different item/m).to_stdout
      end

      it 'requires confirmation before either kind of forgetting' do
        expect(mock_http).not_to receive(:request)
        expect do
          expect { described_class.start(['forget', id, *options]) }.to raise_error(SystemExit)
          expect { described_class.start(['feedback', 'goal-1', 'forgotten', *options]) }.to raise_error(SystemExit)
        end.to output(/requires --confirm.*requires --confirm/m).to_stdout
      end

      it 'validates even local request constraints before dispatch' do
        expect(mock_http).not_to receive(:request)
        expect do
          expect { described_class.start(['concepts', '--limit', '101', *options]) }.to raise_error(SystemExit)
          expect { described_class.start(['concept', '../unscoped', *options]) }.to raise_error(SystemExit)
        end.to output(/whole number.*full concept ID/m).to_stdout
      end

      it 'sends a correction via a bounded UTF-8 stdin line and never echoes it on success' do
        replacement = '受付担当者向けに日本語で要約する'
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true, concept: { value: replacement } } }))
        with_stdin(content: "#{replacement}\n") do
          expect { described_class.start(['correct', id, '--json', '--evidence-id', 'ev1', *options]) }
            .to output(/\A(?!.*受付).*corrected.*ev1/m).to_stdout
        end
        expect_request(method: 'POST', path: "/api/gaia/concepts/#{id}/feedback",
                       body: { outcome: 'corrected', evidence_id: 'ev1', replacement: replacement })
      end

      it 'rejects a missing explicitly requested token file before reading replacement text' do
        expect($stdin).not_to receive(:read)
        expect(mock_http).not_to receive(:request)
        expect do
          expect { described_class.start(['correct', id, '--identity-token-file', "#{token_path}.absent"]) }.to raise_error(SystemExit)
        end.to output(/token/i).to_stdout
      end

      it 'accepts neither oversized multibyte, blank nor multiline replacements' do
        expect(mock_http).not_to receive(:request)
        ["\n", "secret\nsecond", '例' * 107, "bad\xFF".b].each do |input|
          with_stdin(content: input) do
            expect do
              expect { described_class.start(['correct', id, *options]) }.to raise_error(SystemExit)
            end.to output(/\A(?!.*secret).*UTF-8/m).to_stdout
          end
        end
      end

      it 'marks a held concept on the list and shows both owner actions in its detail view' do
        held = concept.merge(forget_pending: true)
        allow(response).to receive(:body).and_return(
          Legion::JSON.dump({ data: { concepts: [held], count: 1, total: 1 } }),
          Legion::JSON.dump({ data: { concept: held } })
        )
        expect { described_class.start(['concepts', *options]) }.to output(/#{id}.*hypothesis.*on hold.*Revisión/m).to_stdout
        expect { described_class.start(['concept', id, *options]) }.to output(/on hold.*keep ID.*forget ID --confirm/m).to_stdout
      end

      { 'confirm' => 'confirmed', 'reject' => 'rejected', 'keep' => 'kept' }.each do |command, outcome|
        it "submits #{outcome} with only the supplied receipt and path ID" do
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true } }))
          expect { described_class.start([command, id, '--evidence-id', 'ev2', *options]) }.to output(/#{outcome}/).to_stdout
          expect_request(method: 'POST', path: "/api/gaia/concepts/#{id}/feedback", body: { outcome: outcome, evidence_id: 'ev2' })
        end
      end

      it 'requires exact confirmation for DELETE and never sends an identity in the payload' do
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true } }))
        expect { described_class.start(['forget', id, '--confirm', '--evidence-id', 'ev3', *options]) }.to output(/forgotten/).to_stdout
        expect_request(method: 'DELETE', path: "/api/gaia/concepts/#{id}", body: { confirm: true, evidence_id: 'ev3' })
      end

      it 'reports a failed mutation without printing the response body or marking success' do
        allow(response).to receive_messages(code: '409', body: 'private value')
        expect do
          expect { described_class.start(['confirm', id, '--json', *options]) }.to raise_error(SystemExit)
        end.to output(/\A(?!.*private value).*not recorded/m).to_stdout
      end
    end

    context 'when inspecting the research behind a goal' do
      let(:goal) do
        { id: 'goal-2', objective: 'Check the release policy', stage: 'feedback', status: 'ready', approach: 'checklist', scope: 'standing', verified: true }
      end
      let(:turn) do
        { id: '8' * 64, stage: 'work', attempt: 1, round: 1, action: 'tool', tool: 'legion-knowledge-query-retrieve',
          question: 'Which checks block a release?', status: 'observed', duration_ms: 12, outcome: 'drafted', provided_to: %w[research work],
          summary: 'Verify delivery independently.', sources: [{ id: 73, digest: 'a' * 64 }, { id: 'runbook:4', digest: 'b' * 64 }] }
      end
      let(:work) { { stage: 'work', status: 'completed', turns: [turn] } }
      let(:data) { { goal: goal, research_status: 'recorded', research_withheld: false, steps: [work] } }

      before { allow(response).to receive(:[]).with('X-Legion-Project').and_return('orchard') }

      def review_reply(**changes)
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: data.merge(changes) }))
      end

      context 'when a citation check blocks the work' do
        let(:blocked) do
          { id: 'goal-2', scope: 'project', status: 'blocked', stage: 'closed', verified: false,
            requires_evidence: true, reason: 'invalid_citation' }
        end
        let(:call) { turn.slice(:id, :attempt, :round, :tool, :status).merge(outcome: 'blocked') }
        let(:calls) do
          [call.merge(id: '6' * 64, outcome: 'drafted'),
           call.merge(id: '7' * 64, tool: 'legion-apollo-knowledge-query_knowledge', round: 2, outcome: 'drafted', status: 'no_evidence'),
           call.merge(attempt: 2, tool: 'legion-llm_plexus-deathmatch-request')]
        end
        let(:stage) { { stage: 'work', status: 'blocked', turns: [], calls: calls } }
        let(:report) { { goal: blocked, research_status: 'withheld', research_withheld: true, steps: [stage] } }

        it 'shows only the permitted receipts in order before the withholding notice and preserves the owner JSON' do
          review_reply(**report)
          output = capture_stdout { described_class.start(%w[review goal-2 --project orchard --stage work --no-color]) }
          expect(output).to match(/invalid citation.*Work · Attempt 1 · Round 1 · legion-knowledge.*Round 2 · legion-apollo.*no evidence/m)
          expect(output).to match(/Attempt 2 · Round 1 · legion-llm_plexus.*observed.*Stage outcome.*blocked.*Research details are unavailable/m)
          expect(output.scan('Call ID').size).to eq(3)
          expect(output).to include(*calls.map { |row| row[:id] })
          expect(output).not_to match(/Question|Assessment|Source|Current draft|feedback|retry/)
          expect { described_class.start(%w[review goal-2 --project orchard --json]) }.to output("#{Legion::JSON.dump(report)}\n").to_stdout
        end

        it 'does not invent a tool from a reason, another stage or a retired turn' do
          review_reply(**report, steps: [{ stage: 'verify', status: 'closed', turns: [] }])
          output = capture_stdout { described_class.start(%w[review goal-2 --project orchard --stage verify --no-color]) }
          expect(output).to include('invalid citation', 'Research details are unavailable')
          expect(output).not_to match(/Call ID|Attempt 1|retry|legion-knowledge/)
          review_reply(**report, steps: [work])
          expect(capture_stdout { described_class.start(%w[review goal-2 --project orchard]) }).not_to match(/runbook|Question|legion-knowledge/)
        end

        it 'reports only typed reasons on a blocked goal without inferring retry permission from its origin' do
          %w[missing_evidence conflicting_evidence invalid_citation].each do |reason|
            review_reply(goal: blocked.merge(reason: reason, origin: 'self'))
            output = capture_stdout { described_class.start(%w[goal goal-2 --no-color]) }
            expect(output).to include(reason.tr('_', ' '))
            expect(output).not_to include('retry')
          end
          [{ reason: "private\e[2J" }, { requires_evidence: false }, { verified: true }, { stage: 'feedback' }, { paused: true }].each do |change|
            review_reply(goal: blocked.merge(change))
            expect(capture_stdout { described_class.start(%w[goal goal-2]) }).not_to match(/invalid citation|private|retry/)
          end
        end

        it 'explains a required review failure on both owner screens and preserves the JSON' do
          messages = { 'missing_review' => 'required review missing', 'invalid_review' => 'required review could not be validated' }
          messages.each do |reason, text|
            view = report.merge(goal: blocked.merge(reason: reason, requires_review: true))
            review_reply(**view)
            %w[goal review].each do |command|
              out = capture_stdout { described_class.start([command, 'goal-2', '--project', 'orchard', '--no-color']) }
              expect(out).to include("Work blocked · #{text}")
              expect(out).not_to include('retry')
            end
            expect(Legion::JSON.load(capture_stdout { described_class.start(%w[review goal-2 --project orchard --json]) })).to eq(view)
          end
        end

        it 'limits the explanation to a current blocked review requirement' do
          item = blocked.merge(reason: 'missing_review', requires_review: true)
          [{ requires_review: false }, { verified: true }, { paused: true }, { stage: 'feedback' },
           { status: 'completed' }, { source_status: 'withheld' }, { outcome: 'cancelled' }, { scope: 'unknown' }].each do |change|
            review_reply(goal: item.merge(change))
            expect(capture_stdout { described_class.start(%w[goal goal-2]) }).not_to include('required review missing')
          end
        end

        it 'rejects unsafe or invented metadata before printing a single receipt' do
          changes = [{ id: 'invalid' }, { attempt: 0 }, { round: '1' }, { tool: "legion-knowledge\e[2J" },
                     { tool: 'legion-invented' }, { status: "observed\u202e" }, { outcome: 'planned' }, { summary: 'private' }]
          changes.each do |change|
            review_reply(**report, steps: [stage.merge(calls: [calls.first, call.merge(change)])])
            expect do
              expect { described_class.start(%w[review goal-2 --project orchard --no-color]) }.to raise_error(SystemExit)
            end.to output(/\A(?!.*(?:Call ID|private|legion-knowledge|\e|\u202e)).*Invalid GAIA goal review/m).to_stdout
          end
        end

        it 'does not accept a call outside the blocked owner projection' do
          [{ research_status: 'disabled' }, { research_withheld: false }, { goal: blocked.merge(source_status: 'withheld') },
           { goal: blocked.merge(status: 'ready') }, { steps: [stage.merge(turns: [turn])] }, { steps: [stage.merge(calls: nil)] }].each do |change|
            review_reply(**report, **change)
            expect do
              expect { described_class.start(%w[review goal-2 --project orchard --no-color]) }.to raise_error(SystemExit)
            end.to output(/\A(?!.*(?:Call ID|runbook)).*Invalid GAIA goal review/m).to_stdout
          end
        end
      end

      context 'with a summary of the earlier judgments' do
        let(:selection) do
          { basis: 'revised_after_feedback', reviewed_approach: 'checklist', verified_results: 6,
            helpful: 0, unhelpful: 6, latest_outcome: 'unhelpful' }
        end

        it 'explains the change separately from the current result on a single owner read' do
          review_reply(goal: goal.merge(approach: 'draft', selection: selection))
          text = capture_stdout { described_class.start(%w[review goal-2 --no-color]) }
          expect(text).to include('switched from checklist to draft', '0 helpful · 6 unhelpful')
          expect(text).to match(/Previous verified results\s*:\s*6.*Last rating\s*:\s*unhelpful/m)
          expect(text).not_to include('Outcome')
          expect(mock_http).to(have_received(:request).once { |request| expect(request.method).to eq('GET') })
        end

        it 'shows a retained approach with the exact latest rating and preserves the original JSON' do
          ratings = selection.merge(basis: 'human_benefit', helpful: 1, unhelpful: 5, latest_outcome: 'helpful')
          item = goal.merge(selection: ratings)
          review_reply(goal: item)
          text = capture_stdout { described_class.start(%w[review goal-2 --no-color]) }
          expect(text).to include('kept the checklist approach', '1 helpful · 5 unhelpful')
          expect(text).to match(/Last rating\s*:\s*helpful/)
          expected = "#{Legion::JSON.dump(data.merge(goal: item))}\n"
          expect { described_class.start(%w[review goal-2 --json]) }.to output(expected).to_stdout
        end

        it 'omits inconsistent or withheld summaries and does not add a judgment to legacy replies' do
          item = goal.merge(approach: 'draft', selection: selection)
          changes = [{ goal: goal }, { goal: item.merge(scope: 'project') }, { goal: item.merge(source_status: 'withheld') },
                     { goal: item.merge(review_status: 'withheld') }, { goal: item, research_withheld: true },
                     { goal: item.merge(selection: selection.merge(reviewed_approach: 'private-label')) },
                     { goal: item.merge(selection: selection.merge(helpful: 2)) },
                     { goal: item.merge(selection: selection.merge(latest_outcome: 'helpful')) }]
          changes.each do |change|
            review_reply(**change)
            selector = change.dig(:goal, :scope) == 'project' ? %w[--project orchard] : []
            text = capture_stdout { described_class.start(['review', 'goal-2', *selector, '--no-color']) }
            expect(text).not_to match(/switched|Last rating|private-label/)
          end
        end
      end

      it 'retrieves the review once through the owner client and identifies the sources and their use' do
        output = capture_stdout { described_class.start(['review', 'goal-2', *options]) }
        expect(output).to match(/Check the release policy.*standing.*ready.*feedback.*checklist.*Work.*1 turn\b/m)
        expect(output).to match(/Turn 1.*legion-knowledge-query-retrieve.*observed.*12 ms.*Which checks.*Verify delivery.*Provided to.*research, work/m)
        expect(output).to match(/#{turn[:id]}.*Source.*73.*a{64}.*Source.*runbook:4.*b{64}/m)
        expect(mock_http).to have_received(:request).once do |request|
          expect([request.method, request.path, request.body]).to eq(['GET', '/api/gaia/goals/goal-2/review', nil])
          expect(request['Authorization']).to eq('Bearer header.payload.signature')
        end
      end

      it 'preserves the scoped JSON data at both executable entry points and requests only the selected stage' do
        args = %w[gaia review goal-2 --stage work --json]
        expected = "#{Legion::JSON.dump(data)}\n"
        expect { Legion::CLI::Interactive.start(args.dup) }.to output(expected).to_stdout
        expect { Legion::CLI::Main.start(['ai', *args]) }.to output(expected).to_stdout
        expect(mock_http).to have_received(:request).twice do |request|
          expect([request.method, request.path, request.body]).to eq(['GET', '/api/gaia/goals/goal-2/review/work', nil])
          expect(request['Authorization']).to be_nil
        end
      end

      it 'separates an empty stage, an unavailable tool and a completed review without inventing sources' do
        tool = turn.merge(status: 'unavailable', summary: 'The index is offline.', sources: [], provided_to: [])
        stop = turn.except(:tool, :question).merge(id: '0' * 64, stage: 'verify', action: 'done', status: 'done',
                                                   outcome: 'ready', duration_ms: 0, summary: 'No new sources.', sources: [], provided_to: [])
        review_reply(steps: [{ stage: 'plan', status: 'pending', turns: [] }, work.merge(turns: [tool]),
                             { stage: 'verify', status: 'completed', turns: [stop] }])
        output = capture_stdout { described_class.start(%w[review goal-2 --no-color]) }
        expect(output).to match(/Plan.*No research turns.*Work.*unavailable.*index is offline.*Verify.*done.*0 ms.*No new sources/m)
        expect(output).not_to include('Digest', 'runbook:4')
      end

      it 'shows earlier references without claiming that a research turn was recorded' do
        reference = turn.slice(:id, :tool, :sources)
        review_reply(research_status: 'legacy', steps: [work.merge(turns: [], references: [reference])])
        output = capture_stdout { described_class.start(%w[review goal-2 --stage work]) }
        expect(output).to match(/Only source references.*Work.*0 turns.*legion-knowledge.*runbook:4.*b{64}/m)
        expect(output).not_to include('Turn 1', 'Question')
      end

      it 'preserves turn order and renders a later tool result independently of an empty first lookup' do
        first = turn.merge(status: 'no_evidence', summary: 'No matching runbook.', sources: [], provided_to: ['research'])
        second = turn.merge(id: '7' * 64, round: 2, tool: 'legion-apollo-knowledge-query_knowledge',
                            status: 'observed', provided_to: ['work'])
        review_reply(goal: goal.except(:objective).merge(scope: 'project'), steps: [work.merge(turns: [first, second])])
        output = capture_stdout { described_class.start(%w[review goal-2 --project orchard --stage work]) }
        expect(output).to match(/project.*2 turns.*Turn 1.*no evidence.*No matching runbook.*Turn 2.*legion-apollo.*Stage outcome.*drafted.*runbook:4/m)
        expect(output).not_to include('Objective')
      end

      it 'shows separate attempts and the reviewer assessment when the same turn number recurs' do
        review = turn.merge(id: '6' * 64, tool: 'legion-llm_plexus-deathmatch-request', attempt: 2, assessment: 'disagreement', current_draft: true)
        review_reply(steps: [work.merge(turns: [turn, review])])
        output = capture_stdout { described_class.start(%w[review goal-2 --no-color]) }
        expect(output).to match(/Attempt 1 · Turn 1.*Attempt 2 · Turn 1.*plexus.*Assessment.*disagreement.*Current draft.*yes/m)
        expect(output.scan('Current draft').size).to eq(1)
      end

      it 'distinguishes a partial report while retaining available turn references' do
        review_reply(research_withheld: true, steps: [{ stage: 'plan', status: 'completed', turns: [] }, work])
        expected = /Some research is unavailable.*Plan.*No research turns available.*Work.*runbook:4/m
        expect { described_class.start(%w[review goal-2]) }.to output(expected).to_stdout
      end

      it 'labels only the research that supports the current plan after a replan' do
        older = turn.merge(stage: 'plan', outcome: 'planned', provided_to: ['plan'])
        current = older.merge(id: '7' * 64, attempt: 2, current_plan: true)
        review_reply(steps: [{ stage: 'plan', status: 'completed', turns: [older, current] }])
        output = capture_stdout { described_class.start(%w[review goal-2 --stage plan]) }
        expect(output).to match(/Plan.*Attempt 1.*Attempt 2.*Current plan.*yes/m)
        expect(output.scan('Current plan').size).to eq(1)
        expect(output).not_to include('Current draft')
      end

      it 'reports an empty history separately from disabled, withheld or inaccessible work' do
        messages = { 'none' => /No research turns recorded for this goal/, 'disabled' => /Research is disabled/, 'withheld' => /unavailable in this context/ }
        messages.each do |status, expected|
          review_reply(research_status: status, steps: [])
          expect { described_class.start(%w[review goal-2]) }.to output(expected).to_stdout
        end
        allow(response).to receive(:code).and_return('409')
        expect do
          expect { described_class.start(%w[review goal-2]) }.to raise_error(SystemExit)
        end.to output(/Research is unavailable.*legion gaia mind/).to_stdout
      end

      it 'keeps the confirmed project in the status command when research is unavailable without fetching another view' do
        allow(response).to receive(:code).and_return('409')
        text = capture_stdout do
          expect { described_class.start(%w[review goal-2 --stage work --project orchard --no-color]) }.to raise_error(SystemExit)
        end
        expect(text).to include('Research is unavailable', 'legion gaia goal goal-2 --project orchard')
        expect(text).not_to match(/gaia mind|runbook|retry/)
        expect(mock_http).to have_received(:request).once do |request|
          expect([request.method, request.path, request['X-Legion-Project']]).to eq(['GET', '/api/gaia/goals/goal-2/review/work', 'orchard'])
        end
      end

      it 'keeps missing goals neutral and requires project confirmation before offering scoped advice' do
        allow(response).to receive(:[]).with('X-Legion-Project').and_return(nil)
        { '404' => 'GAIA could not find this item for you', '409' => 'The daemon did not confirm this project.' }.each do |code, message|
          allow(response).to receive(:code).and_return(code)
          output = capture_stdout do
            expect { described_class.start(%w[review goal-2 --project orchard --json]) }.to raise_error(SystemExit)
          end
          expect(Legion::JSON.load(output)).to eq(error: true, message: message)
        end
        expect(mock_http).to have_received(:request).twice
      end

      it 'rejects both directions of a scope mismatch before showing research in text or JSON' do
        { 'project' => [], 'standing' => %w[--project orchard] }.each do |scope, selector|
          review_reply(goal: goal.merge(scope: scope))
          %w[--no-color --json].each do |format|
            output = capture_stdout do
              expect { described_class.start(['review', 'goal-2', *selector, format]) }.to raise_error(SystemExit)
            end
            expect(output).to include('different research scope')
            expect(output).not_to match(/release policy|runbook:4|legion-knowledge|retry/)
          end
        end
        expect(mock_http).to have_received(:request).exactly(4).times
      end

      it 'keeps Unicode intact and removes terminal escapes from the text report' do
        unsafe = turn.merge(question: "¿Cómo?\e[2J", summary: "確認\u202e", tool: "probe\rname", sources: [{ id: "ref\a", digest: 'c' * 64 }])
        review_reply(steps: [work.merge(turns: [unsafe])])
        output = capture_stdout { described_class.start(%w[review goal-2 --no-color]) }
        expect(output).to include('¿Cómo?', '確認', 'probe name')
        expect(output).not_to match(/[\e\u202e\r\a]/)
      end

      it 'rejects invalid IDs and stage paths before contacting the daemon' do
        expect(mock_http).not_to receive(:request)
        expect do
          expect { described_class.start(%w[review ../other]) }.to raise_error(SystemExit)
          expect { described_class.start(%w[review goal-2 --stage work?project=other]) }.to raise_error(SystemExit)
        end.to output(/Invalid goal.*Choose plan, work or verify/m).to_stdout
      end

      it 'rejects a different goal, a different stage and held work before printing JSON' do
        replies = [data.merge(goal: goal.merge(id: 'other')), data, data.merge(goal: goal.merge(paused: true))]
        allow(response).to receive(:body).and_return(*replies.map { |row| Legion::JSON.dump({ data: row }) })
        expect do
          3.times { expect { described_class.start(%w[review goal-2 --stage plan --json]) }.to raise_error(SystemExit) }
        end.to output(/\A(?!.*runbook:4).*different item.*different research stage.*on hold/m).to_stdout
      end

      it 'validates every turn before printing any part of a malformed review' do
        review_reply(steps: [work.merge(turns: [turn, turn.merge(sources: [nil])])])
        expect do
          expect { described_class.start(%w[review goal-2]) }.to raise_error(SystemExit)
        end.to output(/\A(?!.*runbook:4).*Invalid GAIA goal review/m).to_stdout
      end
    end

    context 'when stored readiness and current verification differ' do
      let(:unverified) { { id: 'goal-2', status: 'ready', stage: 'feedback', verified: false } }

      it 'distinguishes unverified, verified, held and retired items in both lists without changing the JSON' do
        items = [
          unverified,
          unverified.merge(id: 'verified', verified: true),
          unverified.merge(id: 'held', paused: true),
          unverified.merge(id: 'pending', forget_pending: true),
          unverified.merge(id: 'closed', status: 'completed', stage: 'closed'),
          unverified.merge(id: 'stopped', status: 'blocked', stage: 'closed'),
          unverified.merge(id: 'planning', status: 'active', stage: 'plan')
        ]
        allow(response).to receive(:[]).with('X-Legion-Project').and_return('orchard')
        { 'standing' => [], 'project' => %w[--project orchard] }.each do |scope, selector|
          list = { scope: scope, count: items.size, goals: items }
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: list }))
          text = capture_stdout { described_class.start(['goals', *selector, '--no-color']) }
          expect(text).to include('goal-2 [work withheld · feedback]', 'verified [ready · feedback]', 'held [on hold', 'pending [on hold')
          expect(text).to include('closed [completed · closed]', 'stopped [blocked · closed]', 'planning [active · plan]')
          expect(text).not_to include('retry')
          expect { described_class.start(['goals', *selector, '--json']) }.to output("#{Legion::JSON.dump(list)}\n").to_stdout
        end
      end

      it 'labels unavailable work in the agenda, goal and review even when the objective says ready' do
        item = unverified.merge(objective: 'Check whether the release is ready', scope: 'standing')
        agenda = { pursuits: [item] }
        review = { goal: item, research_status: 'withheld', research_withheld: true, steps: [] }
        [
          [%w[mind], agenda, agenda, /goal-2 \[work withheld · feedback\]/],
          [%w[goal goal-2], { goal: item }, item, /Status\s*:\s*work withheld/],
          [%w[review goal-2], review, review, /Progress\s*:\s*work withheld · feedback/]
        ].each do |args, body, expected, label|
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: body }))
          text = capture_stdout { described_class.start([*args, '--no-color']) }
          expect(text).to match(label)
          expect(text).not_to match(/work ready for review|retry|numeric limit|invalid citation/)
          expect { described_class.start([*args, '--json']) }.to output("#{Legion::JSON.dump(expected)}\n").to_stdout
        end
      end

      it 'keeps the permitted retry in the selected project and makes no additional request' do
        item = unverified.merge(scope: 'project', requires_evidence: true, source_status: 'withheld', next_action: 'retry')
        allow(response).to receive(:[]).with('X-Legion-Project').and_return('orchard')
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: item } }))
        text = capture_stdout { described_class.start(%w[goal goal-2 --project orchard --no-color]) }
        expect(text).to match(/Status\s*:\s*work withheld/)
        expect(text).to include('legion gaia feedback goal-2 retry --project orchard')
        expect(mock_http).to(have_received(:request).once { |request| expect(request.method).to eq('GET') })
      end
    end

    context 'with withheld sources' do
      let(:item) do
        { id: 'goal-2', status: 'ready', stage: 'feedback', verified: false,
          requires_evidence: true, source_status: 'withheld', next_action: 'retry' }
      end
      let(:warning) { 'Work withheld because its sources need to be checked again.' }
      let(:hint) { 'legion gaia feedback goal-2 retry' }

      it 'shows an explicit source retry on owner reads and preserves their JSON' do
        agenda = { pursuits: [item] }
        review = { goal: item.merge(scope: 'project', deliverable: 'checklist'), research_status: 'withheld', research_withheld: true, steps: [] }
        allow(response).to receive(:[]).with('X-Legion-Project').and_return('orchard')
        views = [[%w[mind], agenda, agenda], [%w[goal goal-2], { goal: item }, item], [%w[review goal-2 --project orchard], review, review]]
        views.each do |args, data, expected|
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: data }))
          text = capture_stdout { described_class.start([*args, '--no-color']) }
          expect(text).to include(warning, args.include?('--project') ? "#{hint} --project orchard" : hint)
          expect(text).not_to match(/numeric limit|Checklist withheld|work ready for review/)
          expect { described_class.start([*args, '--json']) }.to output("#{Legion::JSON.dump(expected)}\n").to_stdout
        end
        expect(mock_http).to(have_received(:request).exactly(6).times { |request| expect(request.method).to eq('GET') })
      end

      it 'does not infer permission from an unavailable source or a conflicting decision' do
        changes = [{ next_action: 'review' }, { source_status: 'stale' }, { requires_evidence: 'true' }, { verified: true },
                   { status: 'completed', stage: 'closed' }, { paused: true }, { forget_pending: true }, { review_status: 'withheld' },
                   { reason: 'unsupported_details' }, { outcome: 'helpful' }, { deliverable: 'unknown' }, { id: 'bad;command' }]
        rows = changes.each_with_index.map { |change, index| item.merge(id: "case-#{index}").merge(change) }
        rows << item.except(:next_action).merge(id: 'project-goal', scope: 'project')
        rows << item.except(:requires_evidence).merge(id: 'legacy-goal')
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { pursuits: rows } }))
        text = capture_stdout { described_class.start(%w[mind --no-color]) }
        expect(text).not_to include(warning)
        expect(text).not_to include('retry')
      end
    end

    context 'with unsupported details' do
      let(:checklist) do
        { id: 'goal-2', status: 'ready', stage: 'feedback', verified: false, deliverable: 'checklist',
          review_status: 'withheld', reason: 'unsupported_details', next_action: 'retry' }
      end
      let(:hint) { 'legion gaia feedback goal-2 retry' }

      it 'explains an unsupported limit without inferring the requested format from the chosen approach' do
        item = checklist.except(:deliverable).merge(approach: 'checklist')
        report = { pursuits: [item] }
        review = { goal: item.merge(scope: 'standing'), research_status: 'withheld', research_withheld: true, steps: [] }
        allow(response).to receive(:body).and_return(
          Legion::JSON.dump({ data: report }), Legion::JSON.dump({ data: { goal: item } }), Legion::JSON.dump({ data: review })
        )
        [%w[mind], %w[goal goal-2], %w[review goal-2]].each do |args|
          text = capture_stdout { described_class.start([*args, '--no-color']) }
          expect(text).to include('Work withheld', 'numeric limit', hint)
          expect(text).not_to match(/Checklist withheld|cited sources|work ready/)
        end
        expect { described_class.start(%w[review goal-2 --json]) }.to output("#{Legion::JSON.dump(review)}\n").to_stdout
        expect(mock_http).to(have_received(:request).exactly(4).times { |request| expect(request.method).to eq('GET') })
      end

      it 'keeps numeric warnings separate from retry permission for closed, held and unrecognized work' do
        item = checklist.except(:deliverable)
        %w[draft comparison diagnostic_questions].each do |format|
          closed = item.merge(deliverable: format, status: 'completed', stage: 'closed')
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: closed } }))
          text = capture_stdout { described_class.start(%w[goal goal-2 --no-color]) }
          expect(text).to include('numeric limit')
          expect(text).not_to include('retry')
        end
        [{ source_status: 'stale' }, { source_status: 'withheld' }, { paused: true }, { forget_pending: true },
         { deliverable: 'unknown' }, { deliverable: nil }, { verified: true }, { reason: 'unknown' }, { next_action: nil }].each do |change|
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: item.merge(change) } }))
          expect(capture_stdout { described_class.start(%w[goal goal-2 --no-color]) }).not_to include(hint)
        end
      end

      it 'explains a withheld project review before returning and preserves the scoped JSON' do
        review = { goal: checklist.merge(scope: 'project'), research_status: 'withheld', research_withheld: true, steps: [] }
        allow(response).to receive(:[]).with('X-Legion-Project').and_return('orchard')
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: review }))
        output = capture_stdout { described_class.start(%w[review goal-2 --project orchard --no-color]) }
        expect(output).to include('Checklist withheld', 'cited sources', "#{hint} --project orchard", 'Research details are unavailable')
        expect { described_class.start(%w[review goal-2 --project orchard --json]) }.to output("#{Legion::JSON.dump(review)}\n").to_stdout
        expect(mock_http).to have_received(:request).twice do |request|
          expect([request.method, request.path]).to eq(['GET', '/api/gaia/goals/goal-2/review'])
          expect(request['X-Legion-Project']).to eq('orchard')
        end
      end

      it 'offers an explicit retry on the standing goal without exposing or submitting the work' do
        item = checklist.merge(artifact: { title: 'Hidden', body: 'Draft body' })
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: item } }))
        output = capture_stdout { described_class.start(%w[goal goal-2 --no-color]) }
        expect(output).to include('Checklist withheld', hint)
        expect(output).not_to include('Draft body', 'Hidden', 'Inspect research turns')
        expect { described_class.start(%w[goal goal-2 --json]) }.to output("#{Legion::JSON.dump(checklist)}\n").to_stdout
        expect(mock_http).to(have_received(:request).twice { |request| expect(request.method).to eq('GET') })
      end

      it 'explains completed work without inviting a retry and leaves earlier responses unchanged' do
        closed = checklist.merge(status: 'completed', stage: 'closed').except(:next_action)
        legacy = checklist.except(:reason, :next_action, :deliverable, :review_status)
        report = { pursuits: [closed, legacy.merge(id: 'goal-3')] }
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: report }))
        output = capture_stdout { described_class.start(%w[mind --no-color]) }
        expect(output.scan('Checklist withheld').size).to eq(1)
        expect(output).not_to include('retry', 'work ready for review')
      end

      it 'withholds retry advice for holds, unavailable sources, unknown reasons and mismatched states' do
        changes = [{ paused: true }, { forget_pending: true }, { source_status: 'withheld' }, { reason: 'unknown' },
                   { deliverable: 'memo' }, { review_status: 'pending' }, { verified: true }, { next_action: nil },
                   { status: 'blocked', origin: 'self' }, { status: 'completed', stage: 'closed' }]
        changes.each do |change|
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: checklist.merge(change) } }))
          expect(capture_stdout { described_class.start(%w[goal goal-2 --no-color]) }).not_to include('retry')
        end
      end

      it 'prints an agenda command only for a valid ID' do
        report = { pursuits: [checklist, checklist.merge(id: 'unsafe;command')] }
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: report }))
        output = capture_stdout { described_class.start(%w[mind --no-color]) }
        expect(output).to include(hint)
        expect(output.scan('legion gaia feedback').size).to eq(1)
      end
    end

    context 'with a personal pursuit' do
      let(:pursuit) do
        { id: 'goal-2', objective: 'Preparar una lista', status: 'ready', stage: 'feedback', evidence_count: 4, verified: true,
          artifact: { title: 'Lista', body: "Primer punto\nSegundo punto" } }
      end

      it 'shows stored outcomes on the agenda without inviting another review of closed work' do
        accepted = pursuit.merge(status: 'completed', stage: 'closed', outcome: 'helpful')
        declined = pursuit.merge(id: 'goal-3', status: 'abandoned', stage: 'closed', outcome: 'unhelpful', verified: false).except(:artifact)
        report = { goals: [goal.merge(status: 'completed', outcome: 'resolved')], pursuits: [accepted, declined] }
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: report }))
        output = capture_stdout { described_class.start(%w[mind --no-color]) }
        expect(output).to match(/goal-1.*outcome resolved.*goal-2.*outcome helpful.*goal-3.*outcome unhelpful/m)
        expect(output).not_to match(/work ready|Primer punto|retry/)
        expect { described_class.start(%w[mind --json]) }.to output("#{Legion::JSON.dump(report)}\n").to_stdout
        expect(mock_http).to(have_received(:request).twice { |request| expect(request.method).to eq('GET') })
      end

      it 'keeps a verified result readable beside its recorded outcome without changing the detail JSON' do
        closed = pursuit.merge(status: 'completed', stage: 'closed', outcome: 'helpful')
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: closed } }))
        output = capture_stdout { described_class.start(%w[goal goal-2 --no-color]) }
        expect(output).to match(/Outcome\s*:\s*helpful.*Primer punto/m)
        expect { described_class.start(%w[goal goal-2 --json]) }.to output("#{Legion::JSON.dump(closed)}\n").to_stdout
        expect(mock_http).to(have_received(:request).twice { |request| expect(request.method).to eq('GET') })
      end

      it 'never guesses a rating from a completed goal or discloses an outcome while on hold' do
        closed = pursuit.merge(status: 'completed', stage: 'closed')
        [closed, closed.merge(paused: true, outcome: 'helpful'), closed.merge(forget_pending: true, outcome: 'unhelpful')].each do |item|
          allow(response).to receive(:body).and_return(
            Legion::JSON.dump({ data: { pursuits: [item] } }),
            Legion::JSON.dump({ data: { goal: item } })
          )
          agenda = capture_stdout { described_class.start(%w[mind --no-color]) }
          detail = capture_stdout { described_class.start(%w[goal goal-2 --no-color]) }
          expect(agenda + detail).not_to match(/work ready|outcome|helpful/i)
        end
      end

      it 'prints work only on an explicit verified detail request' do
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: pursuit } }))
        expect { described_class.start(['goal', 'goal-2', *options]) }
          .to output(/Preparar una lista.*Evidence.*4.*Lista.*Primer punto\nSegundo punto/m).to_stdout
        expect(mock_http).to have_received(:request) do |request|
          expect(request.path).to eq('/api/gaia/goals/goal-2')
        end
      end

      it 'links a self-selected goal to its research without requesting the history automatically' do
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: pursuit.merge(origin: 'self') } }))
        expect { described_class.start(%w[goal goal-2]) }.to output(/legion gaia review goal-2/).to_stdout
        expect(mock_http).to have_received(:request).once
      end

      it 'does not advertise a research history for an agenda item without a pursuit stage' do
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: goal.merge(origin: 'self') } }))
        expect { described_class.start(%w[goal goal-1]) }.to output(/\A(?!.*gaia review).*Check rollback/m).to_stdout
      end

      it 'does not expose an unverified draft through the detail command' do
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: pursuit.merge(verified: false) } }))
        expect { described_class.start(['goal', 'goal-2', '--json', *options]) }.to output(/\A(?!.*Primer punto).*goal-2/m).to_stdout
      end

      it 'shows a safe explanation, numbered steps and verification criteria for an owner' do
        plan = pursuit.merge(
          why: "Para facilitar la revisión\e[0m", steps: %w[Comparar Revisar], criteria: ["Verificar el margen\u202e"],
          constraint_count: 2, replans: 1
        )
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: plan } }))
        output = capture_stdout { described_class.start(['goal', 'goal-2', *options]) }
        expect(output).not_to match(/[\e\u202e]/)
        expect(output).to match(/Why.*revisión.*Constraints.*2.*Replans.*1/m)
        expect(output).to match(/Steps.*1\. Comparar.*2\. Revisar.*criteria.*Verificar el margen/m)
      end

      it 'keeps pending work on hold and offers keep or explicit forgetting without displaying the artifact' do
        held = pursuit.merge(forget_pending: true)
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { goal: held } }))
        expect { described_class.start(['goal', 'goal-2', *options]) }
          .to output(/\A(?!.*Primer punto).*on hold.*feedback ID kept.*feedback ID forgotten --confirm/m).to_stdout
        expect { described_class.start(['goal', 'goal-2', '--json', *options]) }
          .to output(/\A(?!.*Primer punto).*forget_pending.*true/m).to_stdout
      end

      it 'surfaces held knowledge, legacy goals and pursuits without advertising work or choosing a held goal' do
        held = pursuit.merge(forget_pending: true)
        held_goal = goal.merge(forget_pending: true)
        result = data.merge(goals: [held_goal], selected_goal: held_goal, pursuits: [held], selected_pursuit: held,
                            concepts: [{ id: 'a' * 64, forget_pending: true }], hypotheses: [{ id: 'b' * 64, forget_pending: true }])
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: result }))
        output = capture_stdout { described_class.start(['mind', *options]) }
        expect(output).not_to match(/work ready|Read a new example|Primer punto/)
        expect(output).to match(/No active goal.*a{64}.*on hold.*b{64}.*on hold.*goal-1.*on hold.*goal-2.*on hold/m)
      end

      it 'directs the owner of a paused dependent goal to its concept, with no goal-level decision or artifact' do
        held = pursuit.merge(paused: true)
        allow(response).to receive(:body).and_return(
          Legion::JSON.dump({ data: { pursuits: [held], selected_pursuit: pursuit } }),
          Legion::JSON.dump({ data: { goal: held } })
        )
        report = capture_stdout { described_class.start(['mind', *options]) }
        detail = capture_stdout { described_class.start(['goal', 'goal-2', *options]) }
        expect(report).to match(/No active goal.*goal-2 is paused.*concept on hold/m)
        expect(detail).to include('goal-2 is paused')
        expect(report + detail).not_to match(/feedback ID kept|Primer punto|work ready/)
      end

      it 'summarizes the stage in the human report without showing artifact bodies' do
        result = data.merge(pursuits: [pursuit], selected_pursuit: pursuit, concepts: [{ id: 1 }], hypotheses: [{ id: 2 }])
        allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: result }))
        expect { described_class.start(['mind', *options]) }.to output(/\A(?!.*Primer punto).*Evidence.*4.*Concepts.*1.*goal-2.*work ready/m).to_stdout
      end

      %w[helpful unhelpful cancelled kept forgotten retry].each do |outcome|
        it "submits pursuit outcome #{outcome}" do
          allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true } }))
          flags = outcome == 'forgotten' ? ['--confirm'] : []
          expect { described_class.start(['feedback', 'goal-2', outcome, '--evidence-id', 'proof-1', *flags, *options]) }
            .to output(/Recorded #{outcome}/).to_stdout
          expect(mock_http).to have_received(:request) do |request|
            expected = { outcome: outcome, evidence_id: 'proof-1' }
            expected[:confirm] = true if outcome == 'forgotten'
            expect(Legion::JSON.load(request.body)).to eq(expected)
          end
        end
      end
    end
  end

  describe '#status -- daemon running' do
    before do
      allow(mock_http).to receive(:get).and_return(success_response)
    end

    it 'outputs GAIA Status header' do
      expect { described_class.start(['status', '--no-color']) }.to output(/GAIA Status/).to_stdout
    end

    it 'shows mode in output' do
      expect { described_class.start(['status', '--no-color']) }.to output(/autonomous/).to_stdout
    end

    it 'shows active channels' do
      expect { described_class.start(['status', '--no-color']) }.to output(/alpha/).to_stdout
    end

    it 'shows wired phases' do
      expect { described_class.start(['status', '--no-color']) }.to output(/perception/).to_stdout
    end
  end

  describe '#status -- daemon not running' do
    before do
      allow(mock_http).to receive(:get).and_raise(Errno::ECONNREFUSED)
    end

    it 'outputs not running message' do
      expect { described_class.start(['status', '--no-color']) }.to output(/not running/).to_stdout
    end

    it 'outputs GAIA Status header even when daemon is down' do
      expect { described_class.start(['status', '--no-color']) }.to output(/GAIA Status/).to_stdout
    end
  end

  describe '#status -- JSON mode with daemon running' do
    before do
      allow(mock_http).to receive(:get).and_return(success_response)
    end

    it 'outputs valid JSON' do
      output = capture_stdout { described_class.start(['status', '--json']) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed).to be_a(Hash)
    end

    it 'includes mode in JSON output' do
      output = capture_stdout { described_class.start(['status', '--json']) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:mode]).to eq('autonomous')
    end

    it 'includes started in JSON output' do
      output = capture_stdout { described_class.start(['status', '--json']) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:started]).to eq(true)
    end
  end

  describe '#status -- JSON mode with daemon not running' do
    before do
      allow(mock_http).to receive(:get).and_raise(Errno::ECONNREFUSED)
    end

    it 'outputs JSON with started: false' do
      output = capture_stdout { described_class.start(['status', '--json']) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:started]).to eq(false)
    end

    it 'includes error key in JSON output' do
      output = capture_stdout { described_class.start(['status', '--json']) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:error]).to eq('daemon not running')
    end
  end

  describe '#channels' do
    let(:channels_data) do
      {
        channels: [
          { id: :cli, type: 'CliAdapter', started: true, capabilities: %w[text markdown] },
          { id: :teams, type: 'TeamsAdapter', started: false, capabilities: %w[text] }
        ],
        count:    2
      }
    end

    let(:channels_response) do
      response = instance_double(Net::HTTPOK)
      allow(response).to receive(:body).and_return(JSON.generate({ data: channels_data }))
      response
    end

    before { allow(mock_http).to receive(:get).and_return(channels_response) }

    it 'outputs channel header with count' do
      expect { described_class.start(%w[channels --no-color]) }.to output(/GAIA Channels \(2\)/).to_stdout
    end

    it 'shows channel type' do
      expect { described_class.start(%w[channels --no-color]) }.to output(/CliAdapter/).to_stdout
    end

    it 'shows channel status' do
      expect { described_class.start(%w[channels --no-color]) }.to output(/active/).to_stdout
    end

    it 'shows capabilities' do
      expect { described_class.start(%w[channels --no-color]) }.to output(/text, markdown/).to_stdout
    end

    context 'when daemon not running' do
      before { allow(mock_http).to receive(:get).and_raise(Errno::ECONNREFUSED) }

      it 'shows not running' do
        expect { described_class.start(%w[channels --no-color]) }.to output(/not running/).to_stdout
      end
    end
  end

  describe '#buffer' do
    let(:buffer_data) { { depth: 5, empty: false, max_size: 1000 } }

    let(:buffer_response) do
      response = instance_double(Net::HTTPOK)
      allow(response).to receive(:body) { Legion::JSON.dump({ data: buffer_data }) }
      response
    end

    before { allow(mock_http).to receive(:get).and_return(buffer_response) }

    it 'outputs buffer header' do
      expect { described_class.start(%w[buffer --no-color]) }.to output(/Sensory Buffer/).to_stdout
    end

    it 'prints actual false and true states instead of defaulting to empty' do
      expect { described_class.start(%w[buffer --no-color]) }.to output(/Depth.*5.*Empty.*false/m).to_stdout
      buffer_data.merge!(depth: 0, empty: true)
      expect { described_class.start(%w[buffer --no-color]) }.to output(/Depth.*0.*Empty.*true/m).to_stdout
    end

    it 'rejects an API error instead of displaying an empty buffer' do
      allow(buffer_response).to receive(:body).and_return(Legion::JSON.dump({ error: { code: 'gaia_unavailable' } }))
      expect { described_class.start(%w[buffer --no-color]) }.to raise_error(SystemExit)
    end

    it 'shows depth' do
      expect { described_class.start(%w[buffer --no-color]) }.to output(/5/).to_stdout
    end

    it 'shows max size' do
      expect { described_class.start(%w[buffer --no-color]) }.to output(/1000/).to_stdout
    end

    context 'with --json' do
      it 'outputs JSON' do
        output = capture_stdout { described_class.start(%w[buffer --json]) }
        parsed = JSON.parse(output, symbolize_names: true)
        expect(parsed[:depth]).to eq(5)
      end
    end
  end

  describe '#sessions' do
    let(:sessions_data) { { count: 3, active: true } }

    let(:sessions_response) do
      response = instance_double(Net::HTTPOK)
      allow(response).to receive(:body).and_return(JSON.generate({ data: sessions_data }))
      response
    end

    before { allow(mock_http).to receive(:get).and_return(sessions_response) }

    it 'outputs sessions header' do
      expect { described_class.start(%w[sessions --no-color]) }.to output(/GAIA Sessions/).to_stdout
    end

    it 'shows session count' do
      expect { described_class.start(%w[sessions --no-color]) }.to output(/3/).to_stdout
    end

    it 'shows system active status' do
      expect { described_class.start(%w[sessions --no-color]) }.to output(/true/).to_stdout
    end

    context 'with --json' do
      it 'outputs JSON with count' do
        output = capture_stdout { described_class.start(%w[sessions --json]) }
        parsed = JSON.parse(output, symbolize_names: true)
        expect(parsed[:count]).to eq(3)
      end
    end
  end

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end
end
