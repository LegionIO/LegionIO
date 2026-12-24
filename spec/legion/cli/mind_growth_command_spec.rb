# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'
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
    stub_const('Legion::Extensions::MindGrowth::Runners::Proposer', Module.new do
      def self.get_proposal_object(_id); end
    end)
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
    let(:result) { { success: true, proposals: 3, coverage: 0.72 } }

    before { allow(client).to receive(:growth_status).and_return(result) }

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
      expect(cli).not_to receive(:require).with('legion/extensions/codegen')
      expect(Legion::CLI::Connection).not_to receive(:ensure_llm)
      expect(client).not_to receive(:run_growth_cycle)
      capture_stdout { cli.status }
      expect(Legion::CLI::Connection).to have_received(:ensure_settings).with(resolve_secrets: false)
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
      out, _err, status = Open3.capture3(env, RbConfig.ruby, executable, *args, chdir: RbConfig::CONFIG.fetch('rubylibdir'))
      expect(status).to be_success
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

  describe '#approve' do
    let(:proposal_id) { 'deadbeef-0000-0000-0000-000000000000' }

    context 'when approved' do
      let(:result) { { success: true, approved: true, auto_approved: false } }

      before { allow(client).to receive(:evaluate_proposal).with(proposal_id: proposal_id).and_return(result) }

      it 'shows approval status' do
        output = capture_stdout { described_class.start(['approve', proposal_id, '--no-color']) }
        expect(output).to include('approved')
      end

      it 'truncates id to 8 chars in output' do
        output = capture_stdout { described_class.start(['approve', proposal_id, '--no-color']) }
        expect(output).to include('deadbeef')
      end

      it 'outputs JSON when --json is passed' do
        output = capture_stdout { described_class.start(['approve', proposal_id, '--json']) }
        parsed = JSON.parse(output, symbolize_names: true)
        expect(parsed[:success]).to eq(true)
      end
    end
  end

  describe '#reject_proposal' do
    let(:proposal_id) { 'feedcafe-0000-0000-0000-000000000000' }

    context 'when proposal exists' do
      let(:fake_proposal) do
        obj = Object.new
        def obj.transition!(status); end
        obj
      end

      before do
        allow(Legion::Extensions::MindGrowth::Runners::Proposer)
          .to receive(:get_proposal_object).with(proposal_id).and_return(fake_proposal)
      end

      it 'transitions proposal to rejected' do
        expect(fake_proposal).to receive(:transition!).with(:rejected)
        capture_stdout { described_class.start(['reject', proposal_id, '--no-color']) }
      end

      it 'shows success message' do
        allow(fake_proposal).to receive(:transition!)
        output = capture_stdout { described_class.start(['reject', proposal_id, '--no-color']) }
        expect(output).to include('rejected')
      end

      it 'outputs JSON when --json is passed' do
        allow(fake_proposal).to receive(:transition!)
        output = capture_stdout { described_class.start(['reject', proposal_id, '--json']) }
        parsed = JSON.parse(output, symbolize_names: true)
        expect(parsed[:success]).to eq(true)
        expect(parsed[:status]).to eq('rejected')
      end
    end

    context 'when proposal is not found' do
      before do
        allow(Legion::Extensions::MindGrowth::Runners::Proposer)
          .to receive(:get_proposal_object).with(proposal_id).and_return(nil)
      end

      it 'shows a not-found warning' do
        output = capture_stdout { described_class.start(['reject', proposal_id, '--no-color']) }
        expect(output).to include('not found')
      end
    end
  end

  describe '#build' do
    let(:proposal_id) { 'b00b1e00-0000-0000-0000-000000000000' }

    context 'when build succeeds' do
      let(:result) { { success: true, pipeline: { stage: 'scaffold', status: :running } } }

      before { allow(client).to receive(:build_extension).with(proposal_id: proposal_id).and_return(result) }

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

      before { allow(client).to receive(:build_extension).with(proposal_id: proposal_id).and_return(result) }

      it 'shows failure warning' do
        output = capture_stdout { described_class.start(['build', proposal_id, '--no-color']) }
        expect(output).to include('Build failed')
      end
    end
  end

  describe '#wire' do
    let(:proposal_id) { 'c0ffee00-0000-0000-0000-000000000000' }
    let(:orchestrator) { Legion::Extensions::MindGrowth::Runners::Orchestrator }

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
            category: :cognition, status: :approved, created_at: '2026-03-24' },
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

    it 'truncates ids to 8 chars in table' do
      output = capture_stdout { described_class.start(%w[proposals --no-color]) }
      expect(output).to include('aabbccdd')
      expect(output).not_to include('aabbccdd-1111')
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
      expect(output).to include('Cognitive Architecture Profile')
    end

    it 'shows total extensions' do
      output = capture_stdout { described_class.start(%w[profile --no-color]) }
      expect(output).to include('8')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[profile --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:total_extensions]).to eq(8)
    end
  end

  describe '#health' do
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

    before { allow(client).to receive(:validate_fitness).with(extensions: []).and_return(result) }

    it 'renders the fitness header' do
      output = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(output).to include('Extension Fitness')
    end

    it 'shows extension names and fitness scores' do
      output = capture_stdout { described_class.start(%w[health --no-color]) }
      expect(output).to include('lex-attention')
      expect(output).to include('0.870')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[health --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:ranked]).to be_an(Array)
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
      expect(output).to include('somatic_gate')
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
