# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'legion/cache'
require 'legion/cli/error'
require 'legion/cli/output'
require 'legion/cli/mind_growth_command'

RSpec.describe Legion::CLI::MindGrowth do
  let(:client) { double('MindGrowth::Client') }

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  before do
    stub_const('Legion::Extensions::MindGrowth::Client', Class.new)
    stub_const('Legion::Extensions::MindGrowth::Runners::Orchestrator', Module.new do
      def self.post_build_pipeline(**_kwargs); end
    end)
    allow(Legion::Extensions::MindGrowth::Client).to receive(:new).and_return(client)
    allow(Legion::CLI::Connection).to receive(:ensure_settings).with(resolve_secrets: false)
    allow(Legion::Logging).to receive(:current_settings).and_return({ level: 'error' })
    allow(Legion::Settings).to receive(:dig).and_call_original
    allow(Legion::Settings).to receive(:dig).with(:extensions, :mind_growth, :canary).and_return(nil)
  end

  describe '#status' do
    let(:catalog_path) { 'legion/extensions/agentic/self/metacognition/helpers/constants' }
    let(:result) { { success: true, proposals: 3, coverage: 0.72 } }

    before { allow(client).to receive(:growth_status).and_return(result) }

    it 'holds a status read while the host replaces the proposal settings' do
      allow(Legion::Readiness).to receive(:status).and_return({ settings: false })
      report = Legion::JSON.load(capture_stdout { described_class.start(%w[status --json]) })
      expect(report).to include(success: false, error: 'settings_reloading')
      expect(client).not_to have_received(:growth_status)
    end

    it 'renders the status header' do
      output = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(output).to include('Mind-Growth Status')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[status --json]) }
      parsed = Legion::JSON.load(output)
      expect(parsed[:success]).to eq(true)
    end

    it 'reads ordinary status without loading the editor or starting an inference service' do
      cli = described_class.new
      allow(cli).to receive(:require).with(catalog_path).and_call_original
      expect(cli).not_to receive(:require).with('legion/extensions/codegen')
      expect(Legion::CLI::Connection).not_to receive(:ensure_llm)
      expect(client).not_to receive(:run_growth_cycle)
      capture_stdout { cli.status }
      expect(Legion::CLI::Connection).to have_received(:ensure_settings).with(resolve_secrets: false)
    end

    it 'loads the optional capability catalog before reading status' do
      cli = described_class.new
      expect(cli).to receive(:require).with(catalog_path).ordered.and_call_original
      expect(client).to receive(:growth_status).ordered.and_return(result)
      expect(client).not_to receive(:run_growth_cycle)
      capture_stdout { cli.status }
    end

    it 'keeps a saved failing canary readable in the absence of Self' do
      missing = LoadError.new
      allow(missing).to receive(:path).and_return(catalog_path)
      result.merge!(coverage: 0.0, model_coverage: [], canary: { status: :proposed, assessment_status: :failed, generated: false, activated: false })
      [true, false].each do |json|
        cli = described_class.new([], { json: json })
        allow(cli).to receive(:require).with(catalog_path).and_raise(missing)
        expect(cli).to receive(:handle_exception).with(missing, level: :warn, operation: :mind_growth_catalog)
        output = capture_stdout { cli.status }
        if json
          expect(output).to eq("#{Legion::JSON.dump(result)}\n")
        else
          expect(output).to include('Capability inventory unavailable', 'Local canary', 'failed')
          expect(output).not_to include('model_coverage')
        end
      end
    end

    it 'keeps a measured zero when the catalog has actual entries' do
      result.merge!(coverage: 0.0, model_coverage: [{ model: :global_workspace, coverage: 0.0 }])
      output = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(output).to include('0.0', 'global_workspace')
      expect(output).not_to include('inventory unavailable')
    end

    it 'respects an opt-out even when Self has already been required' do
      result.merge!(model_coverage: [{ model: :global_workspace, coverage: 0.72 }], canary: { assessment_status: :failed })
      [{ agentic: { self: { enabled: false } } }, { blocked: ['lex-agentic-self'] }].each do |policy|
        Legion::Settings.with_overlay(extensions: policy) do
          cli = described_class.new([], { json: true })
          expect(cli).not_to receive(:require).with(catalog_path)
          report = Legion::JSON.load(capture_stdout { cli.status })
          expect(report).to include(success: true, coverage: 0.0, model_coverage: [], canary: { assessment_status: 'failed' })
        end
      end
      expect(result[:model_coverage]).not_to be_empty
    end

    it 'preserves transitive dependency failures from an installed catalog' do
      missing = LoadError.new
      allow(missing).to receive(:path).and_return('nested/library')
      cli = described_class.new
      allow(cli).to receive(:require).with(catalog_path).and_raise(missing)
      expect { cli.status }.to raise_error(LoadError)
      expect(client).not_to have_received(:growth_status)
    end

    it 'keeps legacy canary assessments readable without Eval' do
      cli = described_class.new
      stub_const('Legion::Extensions::Codegen::Client', Class.new)
      allow(Legion::Settings).to receive(:dig).with(:extensions, :mind_growth, :canary).and_return({ source: 'operator' })
      allow(cli).to receive(:require).with(catalog_path).and_call_original
      expect(cli).not_to receive(:require).with('legion/extensions/eval')
      capture_stdout { cli.status }
      expect(client).to have_received(:growth_status).once
    end

    it 'rejects a missing settings directory instead of inspecting another installation' do
      cli = described_class.new([], { config_dir: ' ' })
      expect { cli.status }.to raise_error(Legion::CLI::Error, /config directory/)
      expect(client).not_to have_received(:growth_status)
    end

    it 'refuses to present a cached verdict for another directory in the same process' do
      allow(Legion::CLI::Connection).to receive_messages(settings?: true, config_dir: __dir__)
      expect(Legion::CLI::Connection).not_to receive(:config_dir=)
      cli = described_class.new([], { config_dir: File.dirname(__dir__) })
      expect { cli.status }.to raise_error(Legion::CLI::Error, /already loaded/)
      expect(client).not_to have_received(:growth_status)
    end

    it 'shows the held reason separately from the success of the read' do
      result[:canary] = { success: false, status: :held, reason: :already_attempted, attempt_reason: :ambiguous_edit, correction_status: :ready }
      output = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(output).to include('Local canary', 'already_attempted', 'ambiguous_edit', 'correction_status', 'ready')
      expect(output).not_to include('passed', 'success')
    end

    it 'shows the parent, decision, evidence counts and unresolved checks without printing raw evidence' do
      practice = { attempts: 2, cases: 1, focus: 'public_interface', history_id: 'history-id' }
      result[:canary] = {
        status: :proposed, candidate_id: 'revision-id', original_candidate_id: 'parent-id', decision_id: 'decision-id',
        assessment_status: :failed, effect: :unchanged, unresolved_checks: [:public_interface],
        decision: { strategy: 'statement', comparison: 'static_public_interface', practice: practice, recurring_checks: { checks: ['untrusted label'] } }
      }
      text = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(text).to include('parent-id', 'revision-id', 'decision-id', 'statement', 'attempts', 'cases', 'history-id', 'unresolved_checks', 'failed')
      expect(text).not_to include('untrusted label')
      data = Legion::JSON.load(capture_stdout { described_class.start(%w[status --json]) })
      expect(data.dig(:canary, :decision, :practice)).to eq(practice)
      expect(data.dig(:canary, :assessment_status)).to eq('failed')
    end

    it 'distinguishes regressed measurements from an unchanged rubric without listing metric labels' do
      result[:canary] = {
        assessment_status: :failed, effect: :unchanged, measurement_effect: :regressed,
        measurement_changes: { regressed: ['private_metric'] }
      }
      text = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(text).to include('measurement_effect', 'regressed', 'unchanged')
      expect(text).not_to include('private_metric')
      json = Legion::JSON.load(capture_stdout { described_class.start(%w[status --json]) })
      expect(json[:canary]).to include(effect: 'unchanged', measurement_effect: 'regressed')
    end

    context 'when a saved canary has an explicit comparison method' do
      let(:cli) { described_class.new([], { json: true }) }
      let(:extensions) { {} }

      before do
        hide_const('Legion::Extensions::Eval') if defined?(Legion::Extensions::Eval)
        stub_const('Legion::Extensions::Codegen::Client', Class.new)
        allow(Legion::Settings).to receive(:[]).and_call_original
        allow(Legion::Settings).to receive(:[]).with(:extensions).and_return(extensions)
        allow(Legion::Settings).to receive(:dig).with(:extensions, :mind_growth, :canary).and_return({ comparison: 'static_public_interface' })
      end

      it 'loads Eval for the stored contract without starting another assessment' do
        allow(cli).to receive(:require).with(catalog_path).and_call_original
        expect(cli).to receive(:require).with('legion/extensions/eval').once
        expect(client).not_to receive(:compare_candidate)
        expect(client).not_to receive(:run_growth_cycle)
        capture_stdout { cli.status }
        expect(client).to have_received(:growth_status).once
      end

      it 'withholds the verdict when the optional reviewer is unavailable' do
        error = LoadError.new
        allow(error).to receive(:path).and_return('legion/extensions/eval')
        allow(cli).to receive(:require).with('legion/extensions/eval').and_raise(error)
        allow(cli).to receive(:handle_exception)
        report = Legion::JSON.load(capture_stdout { cli.status })
        expect(report[:canary]).to include(status: 'held', reason: 'eval_unavailable', verified: false)
        expect(client).not_to have_received(:growth_status)
      end

      it 'respects the disabled or blocked reviewer' do
        expect(cli).not_to receive(:require).with('legion/extensions/eval')
        [false, 'false', nil].each do |value|
          extensions[:eval] = { enabled: value }
          expect(Legion::JSON.load(capture_stdout { cli.status }).dig(:canary, :reason)).to eq('eval_disabled')
        end
        extensions.replace(blocked: ['lex-eval'])
        expect(Legion::JSON.load(capture_stdout { cli.status }).dig(:canary, :reason)).to eq('eval_blocked')
        expect(client).not_to have_received(:growth_status)
      end
    end
  end

  describe 'Mind Growth settings' do
    [
      [{ mind_growth: false }, 'mind_growth_disabled'],
      [{ mind_growth: { enabled: false } }, 'mind_growth_disabled'],
      [{ mind_growth: { enabled: 'false' } }, 'mind_growth_disabled'],
      [{ mind_growth: { enabled: nil } }, 'mind_growth_disabled'],
      [{ blocked: ['lex-mind-growth'] }, 'mind_growth_blocked']
    ].each do |config, reason|
      it "holds reads, builds and wiring before dispatch for #{config}" do
        expect(Legion::CLI::Connection).not_to receive(:ensure_cache)
        expect(Legion::Extensions::MindGrowth::Client).not_to receive(:new)
        expect(Legion::Extensions::MindGrowth::Runners::Orchestrator).not_to receive(:post_build_pipeline)
        Legion::Settings.with_overlay(extensions: config) do
          [%w[status], %w[history], %w[profile], %w[health], %w[build fixture], %w[wire fixture]].each do |command|
            output = capture_stdout { described_class.start([*command, '--json']) }
            expect(Legion::JSON.load(output)).to eq(success: false, error: reason)
          end
        end
      end
    end

    it 'reports blocked history without requiring the extension or claiming an empty list' do
      hide_const('Legion::Extensions::MindGrowth')
      cli = described_class.new
      expect(cli).not_to receive(:require).with('legion/extensions/mind_growth')
      Legion::Settings.with_overlay(extensions: { blocked: ['lex-mind-growth'] }) do
        output = capture_stdout { cli.history }
        expect(output).to include('Mind growth blocked')
        expect(output).not_to include('No proposals found')
      end
    end
  end

  describe 'proposal cache lifecycle' do
    let(:cache) { { enabled: true, driver: 'dalli', server: nil, servers: ['cache.example:11211'], cluster: nil, failback_to_local: true } }
    let(:local) { { enabled: true, driver: 'dalli', server: nil, servers: [], cluster: nil } }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('LEGION_MODE').and_return('full')
      allow(Legion::CLI::Connection).to receive(:ensure_cache)
      allow(Legion::Cache).to receive(:connected?).and_return(false, true)
      allow(Legion::Cache).to receive(:setup).and_return(true)
      allow(Legion::Cache).to receive(:shutdown)
      allow(client).to receive(:list_proposals).and_return(success: true, proposals: [], count: 0)
    end

    def read_proposals(args)
      Legion::Settings.with_overlay(cache: cache, cache_local: local) do
        Legion::JSON.load(capture_stdout { described_class.start([*args, '--json']) })
      end
    end

    it 'connects before the first proposal read and closes only its own connection' do
      expect(Legion::CLI::Connection).to receive(:ensure_cache).ordered
      expect(Legion::Cache).to receive(:setup).ordered do
        expect(Legion::Settings[:cache_local][:enabled]).to be(false)
        expect(Legion::Settings[:cache][:servers]).to eq(cache[:servers])
        true
      end
      expect(client).to receive(:growth_status).ordered.and_return(success: true, proposals: { total: 1 })
      expect(Legion::Cache).to receive(:shutdown).ordered
      expect(read_proposals(%w[status]).dig(:proposals, :total)).to eq(1)
    end

    it 'reports local reactor evidence without treating a lease URI as a cache credential or reporting zero proposals' do
      cache.merge!(username: 'lease://cache#username', password: 'lease://cache#password')
      allow(Legion::Cache).to receive(:connected?).and_return(false)
      allow(client).to receive(:growth_status).and_return(success: true, proposals: { total: 0 }, reactor: { available: true, trials: [] })
      expect(Legion::Cache).not_to receive(:setup)
      expect(client).not_to receive(:approve_proposal)

      status = read_proposals(%w[status])
      expect(status).to include(success: true, proposal_cache: 'unavailable', proposals: nil, reactor: { available: true, trials: [] })
      expect(read_proposals(%w[approve fixture])).to eq(success: false, error: 'cache_unavailable')
    end

    it 'respects Lite selected by settings when the environment did not select a mode' do
      allow(ENV).to receive(:[]).with('LEGION_MODE').and_return(nil)
      Legion::Settings.with_overlay(mode: 'lite') do
        expect(read_proposals(%w[history])[:success]).to be(true)
      end
      expect(Legion::CLI::Connection).not_to have_received(:ensure_cache)
      expect(Legion::Cache).not_to have_received(:setup)
    end

    it 'uses an explicitly configured local tier without starting a default shared backend' do
      cache[:servers] = []
      local[:server] = 'cache.example'
      expect(Legion::Cache).to receive(:setup) do
        expect(Legion::Settings[:cache][:enabled]).to be(false)
        expect(Legion::Settings[:cache_local][:enabled]).to be(true)
        true
      end
      expect(read_proposals(%w[history])[:success]).to be(true)
    end

    it 'does not reconfigure or close a connection supplied by its caller' do
      allow(Legion::Cache).to receive(:connected?).and_return(true)
      expect(read_proposals(%w[proposals])[:success]).to be(true)
      expect(Legion::Cache).not_to have_received(:setup)
      expect(Legion::Cache).not_to have_received(:shutdown)
    end

    it 'does not guess localhost for empty, disabled, malformed or lite configurations' do
      cache[:enabled] = false
      read_proposals(%w[history])
      cache[:enabled] = true
      [[], [' '], [':11211'], ['redis:///0']].each do |servers|
        cache[:servers] = servers
        read_proposals(%w[history])
      end
      cache[:servers] = ['cache.example']
      allow(ENV).to receive(:[]).with('LEGION_MODE').and_return('lite')
      read_proposals(%w[history])
      expect(Legion::CLI::Connection).not_to have_received(:ensure_cache)
      expect(Legion::Cache).not_to have_received(:setup)
    end

    it 'withholds a decision when a configured backend cannot be opened' do
      allow(Legion::Cache).to receive(:setup).and_return(false)
      expect(client).not_to receive(:approve_proposal)
      expect(read_proposals(%w[approve fixture])).to eq(success: false, error: 'cache_unavailable')
      expect(Legion::Cache).to have_received(:shutdown).once
    end

    it 'records a rejection under the selected profile and reports its cache acknowledgement' do
      allow(Legion::CLI::Connection).to receive(:settings?).and_return(false)
      allow(Legion::Settings).to receive(:loaded?).and_return(false)
      expect(Legion::CLI::Connection).to receive(:config_dir=).with(__dir__).ordered
      expect(Legion::Cache).to receive(:setup).ordered.and_return(true)
      expect(client).to receive(:reject_proposal).with(proposal_id: 'fixture', reason: nil).ordered
                                                 .and_return(success: true, status: :rejected, manual_decision: :rejected, cache_saved: true)
      expect(read_proposals(['reject', 'fixture', '--config-dir', __dir__])).to include(manual_decision: 'rejected', cache_status: 'acknowledged')
    end
  end

  describe 'standalone status' do
    def write_fixture(root:, **)
      path = 'spec/timer_spec.rb'
      source = <<~RUBY
        RSpec.describe Timer do
          before { allow(Legion::Settings).to receive(:dig).with(:agents, :directory).and_return(nil) }
          it { expect(described_class.new.active?).to be false }
          it { expect(Legion::Extensions.load_yaml_agents).to eq([]) }
        end
      RUBY
      files = [{ path: path, sha256: Digest::SHA256.hexdigest(source) }]
      scope = { source: 'operator', repository: 'example/timers', base_revision: 'a' * 40, objective: 'Isolate the fixtures', files: files }
      evidence = scope.slice(:source)
      case_id = Digest::SHA256.hexdigest(Legion::JSON.dump(scope.values_at(:repository, :base_revision, :objective, :files) + [evidence]))
      edit = { path: path, before: 'described_class.new', after: 'described_class.allocate' }
      candidate_id = Digest::SHA256.hexdigest(Legion::JSON.dump([case_id, { path => source.sub(edit[:before], edit[:after]) }]))
      proposal = { case_id: case_id, candidate_id: candidate_id, edits: [edit], status: 'proposed', activated: false, verified: false, evidence: evidence }
      proposal.merge!(scope.slice(:repository, :base_revision), files: [path])
      growth = { enabled: true, autonomous_build: true, base_path: root, canary: scope, canary_limits: { max_revisions: 1 } }
      FileUtils.mkdir_p(File.join(root, 'source/spec'))
      Dir.mkdir(File.join(root, 'settings'))
      File.write(File.join(root, 'source', path), source)
      File.write(File.join(root, "candidate-#{case_id}.json"), Legion::JSON.dump(proposal))
      File.write(File.join(root, 'settings/growth.json'), Legion::JSON.dump({ extensions: { mind_growth: growth } }))
      { case_id: case_id, candidate_id: candidate_id, method: 'static_fixture_checks', assessment_reason: 'static_fixture_checks', executed: false }
    end

    def read_status(root:, command:, **)
      env = { 'HOME' => root, 'TMPDIR' => root, 'LEGION_SETTINGS_DIRS' => File.join(root, 'empty'), 'LEGION_DNS_BOOTSTRAP' => 'false' }
      executable = File.expand_path('../../../exe/legionio', __dir__)
      args = ['ai', command, 'status', '--config-dir', File.join(root, 'settings'), '--json']
      # A standalone operator runs outside the checkout containing the fixtures.
      out, err, status = Open3.capture3(env, RbConfig.ruby, executable, *args, chdir: RbConfig::CONFIG.fetch('rubylibdir'))
      expect(status).to be_success, err
      expect(out.lines.size).to eq(1)
      Legion::JSON.load(out).fetch(:canary)
    end

    it 'restores a failed proposal in a fresh process and ignores a pass for a different candidate' do
      Dir.mktmpdir('growth-status-', File.expand_path('../../../tmp', __dir__)) do |dir|
        root = File.realpath(dir)
        receipt = write_fixture(root: root)
        file = File.join(root, "assessment-#{receipt[:candidate_id]}.json")
        failure = receipt.merge(assessment_status: 'failed', failed_checks: ['isolated_settings'])
        File.write(file, Legion::JSON.dump(failure))
        saved = read_status(root: root, command: 'mind-growth')
        expect(saved).to include(candidate_id: receipt[:candidate_id], generated: false, activated: false, verified: false,
                                 assessment_status: 'failed', failed_checks: ['isolated_settings'], revision_status: 'ready')
        expect(File.read(file)).to eq(Legion::JSON.dump(failure))
        File.write(file, Legion::JSON.dump(receipt.merge(candidate_id: 'b' * 64, assessment_status: 'passed', failed_checks: [])))
        unknown = read_status(root: root, command: 'mind_growth')
        expect(unknown).to include(candidate_id: receipt[:candidate_id], generated: false, activated: false, assessment_status: 'unassessed')
        expect(Dir.glob(File.join(root, '*attempt*.json'))).to be_empty
      end
    end
  end

  describe '#propose' do
    let(:proposal_id) { 'abc12345-0000-0000-0000-000000000000' }

    context 'when proposal succeeds' do
      let(:result) { { success: true, proposal: { id: proposal_id } } }

      before { allow(client).to receive(:propose_concept).and_return(result) }

      it 'shows a success message with proposal id' do
        output = capture_stdout { described_class.start(%w[propose --no-color]) }
        expect(output).to include('Proposal created')
        expect(output).to include(proposal_id)
      end

      it 'outputs JSON when --json is passed' do
        output = capture_stdout { described_class.start(%w[propose --json]) }
        parsed = JSON.parse(output, symbolize_names: true)
        expect(parsed[:success]).to eq(true)
      end

      it 'forwards --category as symbol' do
        expect(client).to receive(:propose_concept).with(
          hash_including(category: :cognition)
        ).and_return(result)
        capture_stdout { described_class.start(%w[propose --category cognition --no-color]) }
      end
    end

    context 'when proposal is rejected as redundant' do
      let(:result) { { success: false, error: :redundant } }

      before { allow(client).to receive(:propose_concept).and_return(result) }

      it 'shows a warning' do
        output = capture_stdout { described_class.start(%w[propose --no-color]) }
        expect(output).to include('redundant')
      end
    end
  end

  describe 'owner review' do
    let(:proposal_id) { 'deadbeef-0000-0000-0000-000000000000' }
    let(:approval) do
      { success: true, proposal_id: proposal_id, status: :approved, manual_decision: :approved,
        score_source: :supplied, passing_evaluation: true, cache_saved: true }
    end

    before do
      allow(client).to receive(:approve_proposal).with(proposal_id: proposal_id).and_return(approval)
      expect(client).not_to receive(:evaluate_proposal)
      expect(client).not_to receive(:build_extension)
    end

    it 'records an explicit owner decision and shows only the existing evaluation' do
      output = capture_stdout { described_class.start(['approve', proposal_id, '--no-color']) }
      expect(client).to have_received(:approve_proposal).once
      expect(output).to include(proposal_id, 'manual_decision', 'approved', 'supplied', 'passed', 'acknowledged')
    end

    it 'distinguishes fallback scores and unconfirmed cache writes' do
      approval.merge!(score_source: :fallback, passing_evaluation: false, cache_saved: false)
      output = capture_stdout { described_class.start(['approve', proposal_id, '--json']) }
      expect(output.lines.size).to eq(1)
      expect(Legion::JSON.load(output)).to include(manual_decision: 'approved', evaluation_status: 'unmeasured',
                                                   cache_status: 'unconfirmed', passing_evaluation: false, cache_saved: false)
      text = capture_stdout { described_class.start(['approve', proposal_id, '--no-color']) }
      expect(text).to include('unmeasured', 'unconfirmed')
      expect(text).not_to include('passed', 'acknowledged')
    end

    it 'does not infer measurement or cache persistence from a legacy response' do
      approval.replace(success: true, proposal_id: proposal_id, status: :approved)
      output = capture_stdout { described_class.start(['approve', proposal_id, '--json']) }
      expect(Legion::JSON.load(output)).to include(evaluation_status: 'unmeasured', cache_status: 'unconfirmed')
    end

    it 'submits rejection and its reason through governance independently of the evaluation' do
      result = approval.merge(status: :rejected, manual_decision: :rejected, score_source: :model, passing_evaluation: false, reason: 'Out of scope')
      expect(client).to receive(:reject_proposal).with(proposal_id: proposal_id, reason: 'Out of scope').once.and_return(result)
      output = capture_stdout { described_class.start(['reject', proposal_id, '--reason', 'Out of scope', '--json']) }
      expect(Legion::JSON.load(output)).to include(proposal_id: proposal_id, manual_decision: 'rejected', reason: 'Out of scope',
                                                   evaluation_status: 'failed', cache_status: 'acknowledged')
    end

    it 'leaves a passing score visible after an owner rejection' do
      result = approval.merge(status: :rejected, manual_decision: :rejected)
      allow(client).to receive(:reject_proposal).with(proposal_id: proposal_id, reason: nil).and_return(result)
      output = capture_stdout { described_class.start(['reject', proposal_id, '--no-color']) }
      expect(output).to include('rejected', 'passed', 'acknowledged')
    end

    it 'reports an unknown proposal as an error without fabricating a decision' do
      allow(client).to receive(:reject_proposal).and_return(success: false, error: :not_found)
      output = capture_stdout { described_class.start(['reject', proposal_id, '--json']) }
      expect(Legion::JSON.load(output)).to eq(success: false, error: 'not_found')
      expect(capture_stdout { described_class.start(['reject', proposal_id, '--no-color']) }).to include('not found')
    end
  end

  describe '#build' do
    let(:proposal_id) { 'b00b1e00-0000-0000-0000-000000000000' }

    before do
      stub_const('Legion::Extensions::Exec::Runners::Bundler', Module.new)
      stub_const('Legion::Extensions::Codegen::Client', Class.new)
    end

    it 'holds an approved build on older clients instead of invoking an unchecked builder' do
      expect(client).not_to receive(:build_extension)
      output = capture_stdout { described_class.start(['build', proposal_id, '--json']) }
      expect(Legion::JSON.load(output)).to eq(success: false, error: 'verified_build_unavailable')
    end

    it 'respects the disabled verifier and blocked editor even when the modules are loaded' do
      allow(client).to receive(:build_approved_extension)
      [{ exec: { enabled: false } }, { blocked: ['lex-codegen'] }].zip(%w[exec_disabled codegen_blocked]).each do |config, reason|
        Legion::Settings.with_overlay(extensions: config) do
          output = capture_stdout { described_class.start(['build', proposal_id, '--json']) }
          expect(Legion::JSON.load(output)).to include(success: false, error: reason)
        end
      end
      expect(client).not_to have_received(:build_approved_extension)
    end

    it 'reports a finished verification without claiming activation' do
      allow(client).to receive(:build_approved_extension).and_return(success: true, proposal: { status: :passing })
      output = capture_stdout { described_class.start(['build', proposal_id, '--no-color']) }
      expect(output).to include('Build pipeline passed')
      expect(output).not_to include('activated')
    end

    context 'when build succeeds' do
      let(:result) { { success: true, pipeline: { stage: 'scaffold', status: :running } } }

      before { allow(client).to receive(:build_approved_extension).with(proposal_id: proposal_id).and_return(result) }

      it 'shows build started message' do
        output = capture_stdout { described_class.start(['build', proposal_id, '--no-color']) }
        expect(output).to include('Build pipeline started')
      end

      it 'outputs JSON when --json is passed' do
        output = capture_stdout { described_class.start(['build', proposal_id, '--json']) }
        parsed = JSON.parse(output, symbolize_names: true)
        expect(parsed[:success]).to eq(true)
      end
    end

    context 'when build fails' do
      let(:result) { { success: false, error: 'proposal not approved' } }

      before { allow(client).to receive(:build_approved_extension).with(proposal_id: proposal_id).and_return(result) }

      it 'shows failure warning' do
        output = capture_stdout { described_class.start(['build', proposal_id, '--no-color']) }
        expect(output).to include('Build failed')
      end

      it 'shows the failed stage when the last error has no reason and keeps raw details out of text' do
        result.replace(success: false, pipeline: { stage: :failed, errors: [{ stage: :test, error: 'build timeout exceeded' }] })
        output = capture_stdout { described_class.start(['build', proposal_id, '--no-color']) }
        expect(output).to include('Build failed: test')
        expect(output).not_to include('build timeout exceeded')
      end

      it 'preserves an unknown proposal response without adding a build status' do
        result.replace(success: false, error: :not_found)
        output = capture_stdout { described_class.start(['build', proposal_id, '--json']) }
        expect(Legion::JSON.load(output)).to eq(success: false, error: 'not_found')
      end
    end
  end

  describe '#wire' do
    let(:proposal_id) { 'c0ffee00-0000-0000-0000-000000000000' }
    let(:orchestrator) { Legion::Extensions::MindGrowth::Runners::Orchestrator }

    it 'requires an explicit phase to be checked against the approved registration' do
      stub_const('Legion::Extensions::MindGrowth::Runners::Orchestrator', Module.new do
        def self.post_build_pipeline(proposal_id:, expected_phase: nil, **)
          { proposal_id: proposal_id, phase: expected_phase, activated: false, reason: :phase_not_registered }
        end
      end)

      output = capture_stdout { described_class.start(['wire', proposal_id, '--phase', 'verify', '--json']) }
      expect(Legion::JSON.load(output)).to include(proposal_id: proposal_id, phase: 'verify', activated: false, reason: 'phase_not_registered')
    end

    it 'holds the request when an older companion cannot check the explicit phase' do
      expect(orchestrator).not_to receive(:post_build_pipeline)
      output = capture_stdout { described_class.start(['wire', proposal_id, '--phase', 'verify', '--json']) }
      expect(Legion::JSON.load(output)).to include(activated: false, skipped: true, reason: 'phase_check_unavailable')
    end

    context 'when wire and activate succeed' do
      let(:result) { { wire: { success: true }, integration_test: { success: true }, activated: true } }

      before { allow(orchestrator).to receive(:post_build_pipeline).with(proposal_id: proposal_id).and_return(result) }

      it 'shows activated status' do
        output = capture_stdout { described_class.start(['wire', proposal_id, '--no-color']) }
        expect(output).to include('activated')
      end

      it 'includes the proposal id in the output' do
        output = capture_stdout { described_class.start(['wire', proposal_id, '--no-color']) }
        expect(output).to include(proposal_id)
      end
    end

    context 'when proposal is skipped' do
      let(:result) { { skipped: true, reason: 'proposal not found' } }

      before { allow(orchestrator).to receive(:post_build_pipeline).with(proposal_id: proposal_id).and_return(result) }

      it 'shows skipped status with reason' do
        output = capture_stdout { described_class.start(['wire', proposal_id, '--no-color']) }
        expect(output).to match(/skipped|not found/)
      end
    end

    context 'when an error is returned' do
      let(:result) { { error: 'build artifact missing' } }

      before { allow(orchestrator).to receive(:post_build_pipeline).with(proposal_id: proposal_id).and_return(result) }

      it 'shows error status' do
        output = capture_stdout { described_class.start(['wire', proposal_id, '--no-color']) }
        expect(output).to include('build artifact missing')
      end
    end

    context 'when wire completes but activation is pending' do
      let(:result) { { wire: { success: true }, integration_test: { success: false } } }

      before { allow(orchestrator).to receive(:post_build_pipeline).with(proposal_id: proposal_id).and_return(result) }

      it 'shows partial status' do
        output = capture_stdout { described_class.start(['wire', proposal_id, '--no-color']) }
        expect(output).to match(/partial|Wire/)
      end
    end

    context 'when the orchestrator raises' do
      before { allow(orchestrator).to receive(:post_build_pipeline).and_raise(StandardError, 'unexpected failure') }

      it 'shows error status and does not re-raise' do
        output = capture_stdout { described_class.start(['wire', proposal_id, '--no-color']) }
        expect(output).to include('unexpected failure')
      end
    end
  end

  describe '#proposals' do
    let(:result) do
      {
        success:   true,
        proposals: [
          { id: 'aabbccdd-1111-0000-0000-000000000000', name: 'attention_gate',
            category: :cognition, status: :approved, manual_decision: :approved, score_source: :fallback, created_at: '2026-03-24' },
          { id: 'eeff0011-2222-0000-0000-000000000000', name: 'belief_updater',
            category: :inference, status: :proposed, created_at: '2026-03-23' }
        ],
        count:     2
      }
    end

    before { allow(client).to receive(:list_proposals).and_return(result) }

    it 'renders a table with proposal names' do
      output = capture_stdout { described_class.start(%w[proposals --no-color]) }
      expect(output).to include('attention_gate')
      expect(output).to include('belief_updater')
    end

    it 'shows the complete actionable ID and separates manual review from score provenance' do
      output = capture_stdout { described_class.start(%w[proposals --no-color]) }
      expect(output).to include('aabbccdd-1111-0000-0000-000000000000', 'MANUAL_DECISION', 'SCORE_SOURCE', 'fallback')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[proposals --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:proposals]).to be_an(Array)
      expect(parsed[:proposals].size).to eq(2)
    end

    it 'shows warning when no proposals found' do
      allow(client).to receive(:list_proposals).and_return({ success: true, proposals: [], count: 0 })
      output = capture_stdout { described_class.start(%w[proposals --no-color]) }
      expect(output).to include('No proposals found')
    end

    it 'forwards --status as symbol' do
      expect(client).to receive(:list_proposals).with(hash_including(status: :approved)).and_return(result)
      capture_stdout { described_class.start(%w[proposals --status approved --no-color]) }
    end
  end

  describe '#profile' do
    let(:result) do
      {
        success:          true,
        total_extensions: 8,
        overall_coverage: 0.65,
        model_coverage:   {
          global_workspace: { coverage: 0.8, missing: %w[broadcasting] },
          free_energy:      { coverage: 0.5, missing: %w[prediction free_energy] }
        }
      }
    end

    before { allow(client).to receive(:cognitive_profile).and_return(result) }

    it 'renders the profile header' do
      output = capture_stdout { described_class.start(%w[profile --no-color]) }
      expect(output).to include('Cognitive Architecture Profile', 'global_workspace', 'broadcasting', 'free_energy')
    end

    it 'renders the current array of models with unverified operations separate from missing ones' do
      result.merge!(inventory_source: :catalog, model_coverage: [
                      { model: :global_workspace, coverage: 0.6, missing: [:attention], unverified: [:broadcasting] },
                      { model: :free_energy, coverage: 0.0, missing: %i[prediction belief_revision], unverified: [] }
                    ])
      text = capture_stdout { described_class.start(%w[profile --no-color]) }
      expect(text).to include('catalog', 'UNVERIFIED', 'global_workspace', 'attention', 'broadcasting', 'prediction, belief_revision')
      report = Legion::JSON.load(capture_stdout { described_class.start(%w[profile --json]) })
      expect(report).to eq(Legion::JSON.load(Legion::JSON.dump(result)))
    end

    it 'distinguishes an unavailable catalog from measured zero coverage' do
      result.merge!(inventory_source: :unavailable, overall_coverage: 0.0, total_extensions: 0, model_coverage: [])
      text = capture_stdout { described_class.start(%w[profile --no-color]) }
      expect(text).to include('No capability catalog')
      expect(text).not_to include('overall_coverage')
      result[:inventory_source] = :supplied
      expect(capture_stdout { described_class.start(%w[profile --no-color]) }).to include('overall_coverage', '0.0')
    end

    it 'shows total extensions' do
      output = capture_stdout { described_class.start(%w[profile --no-color]) }
      expect(output).to include('8')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[profile --json]) }
      parsed = Legion::JSON.load(output)
      expect(parsed[:total_extensions]).to eq(8)
    end
  end

  describe '#health' do
    let(:registry) { Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry }
    let(:observations) do
      [
        { name: 'lex-attention', invocation_count: 50, health_score: 0.8, error_rate: 0.02, avg_latency_ms: 5 },
        { name: 'lex-memory', invocation_count: 2, health_score: 0.0 }
      ]
    end
    let(:entries) do
      observations.map { |entry| entry.merge(description: 'private metadata') } +
        [{ name: 'seeded', invocation_count: 0, health_score: 1.0 }, { name: 'unknown' }]
    end
    let(:result) do
      {
        success:                true,
        ranked:                 [
          { name: 'lex-attention', fitness: 0.87 },
          { name: 'lex-memory',    fitness: 0.54 }
        ],
        prune_candidates:       [],
        improvement_candidates: []
      }
    end

    before do
      require 'legion/extensions/agentic/self/metacognition/runners/registry'
      allow(registry).to receive(:list_extensions).with(status: 'active').and_return(success: true, extensions: entries)
      allow(client).to receive(:validate_fitness).with(extensions: observations).and_return(result)
    end

    it 'renders the fitness header' do
      output = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(output).to include('Extension Fitness')
    end

    it 'shows extension names and fitness scores' do
      output = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(output).to include('lex-attention')
      expect(output).to include('0.870', 'unreported')
    end

    it 'shows recorded activity separately from fitness and names the effect of defaults' do
      result[:ranked] = [{ name: 'lex-memory', invocation_count: 2, fitness: 0.19 }]
      text = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(text).to include('INVOCATIONS', 'initial health values', 'configured defaults')
      expect(text).to match(/lex-memory\s+2\s+0\.190/)
    end

    it 'scores only observed entries and preserves the JSON result without opening services' do
      expect(Legion::CLI::Connection).not_to receive(:ensure_data)
      expect(Legion::CLI::Connection).not_to receive(:ensure_cache)
      expect(registry).not_to receive(:seed_from_constants)
      output = capture_stdout { described_class.start(%w[health --json]) }
      expect(client).to have_received(:validate_fitness).with(extensions: observations).once
      expect(Legion::JSON.load(output)).to eq(result)
    end

    it 'distinguishes an empty registry from active extensions without observations' do
      expect(client).not_to receive(:validate_fitness)
      entries.clear
      text = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(text).to include('No active extensions', 'this process')
      entries << { name: 'seeded', invocation_count: 0, health_score: 1.0 }
      entries << { name: 'missing', invocation_count: 9 }
      entries << { name: 'malformed', invocation_count: 3, health_score: 1.0, error_rate: 'unknown' }
      text = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(text).to include('No usable activity measurements')
      report = Legion::JSON.load(capture_stdout { described_class.start(%w[health --json]) })
      expect(report).to include(measured: false, ranked: [], reason: 'no_observations')
    end

    it 'does not turn an unavailable registry or a missing score into a measured zero' do
      result[:ranked] = [{ name: 'lex-attention', fitness: nil }]
      text = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(text).to include('unmeasured')
      expect(text).not_to include('0.000')

      allow(registry).to receive(:list_extensions).and_return(success: false, error: :unavailable)
      report = Legion::JSON.load(capture_stdout { described_class.start(%w[health --json]) })
      expect(report).to include(success: false, error: 'registry_unavailable')
    end

    [
      [{ agentic: { self: { enabled: false } } }, 'agentic_self_disabled'],
      [{ agentic: { enabled: 'true' } }, 'agentic_self_disabled'],
      [{ agentic: { self: { enabled: 'false' } } }, 'agentic_self_disabled'],
      [{ agentic: { self: { metacognition: { enabled: nil } } } }, 'agentic_self_disabled'],
      [{ blocked: ['lex-agentic-self'] }, 'agentic_self_blocked']
    ].each do |config, reason|
      it "respects #{config} even with a previously loaded registry" do
        expect(registry).not_to receive(:list_extensions)
        expect(client).not_to receive(:cognitive_profile)
        Legion::Settings.with_overlay(extensions: config) do
          %w[profile health].each do |command|
            output = capture_stdout { described_class.start([command, '--json']) }
            expect(Legion::JSON.load(output)).to eq(success: false, error: reason)
          end
        end
      end
    end
  end

  describe '#report' do
    let(:result) do
      { success: true, total_cycles: 5, proposals_created: 12, extensions_built: 3 }
    end

    before { allow(client).to receive(:session_report).and_return(result) }

    it 'renders the report header' do
      output = capture_stdout { described_class.start(%w[report --no-color]) }
      expect(output).to include('Mind-Growth Report')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[report --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:total_cycles]).to eq(5)
    end
  end

  describe '#history' do
    let(:result) do
      {
        success:   true,
        proposals: [
          { id: 'cafe1234-0000-0000-0000-000000000000', name: 'somatic_gate',
            category: :affect, status: :active, created_at: '2026-03-22' }
        ],
        count:     1
      }
    end

    before { allow(client).to receive(:list_proposals).and_return(result) }

    it 'renders proposal history table' do
      output = capture_stdout { described_class.start(%w[history --no-color]) }
      expect(output).to include('somatic_gate', 'cafe1234-0000-0000-0000-000000000000', 'SCORE_SOURCE')
    end

    it 'defaults to limit 50' do
      expect(client).to receive(:list_proposals).with(hash_including(limit: 50)).and_return(result)
      capture_stdout { described_class.start(%w[history --no-color]) }
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[history --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:proposals]).to be_an(Array)
    end
  end

  describe 'extension guard' do
    before { hide_const('Legion::Extensions::MindGrowth') }

    let(:cli) { described_class.new }

    def missing_feature(path:, **)
      error = LoadError.new
      allow(error).to receive(:path).and_return(path)
      allow(cli).to receive(:require).with('legion/extensions/mind_growth').and_raise(error)
    end

    it 'raises CLI::Error when the extension is not installed' do
      missing_feature(path: 'legion/extensions/mind_growth')
      expect { cli.status }.to raise_error(Legion::CLI::Error, /lex-mind-growth/)
    end

    it 'preserves a missing dependency error from an installed extension' do
      missing_feature(path: 'nested/dependency')
      expect { cli.status }.to raise_error(LoadError)
    end
  end
end
