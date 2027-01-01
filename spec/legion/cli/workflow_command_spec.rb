# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/workflow_command'
require 'legion/workflow/manifest'
require 'legion/workflow/loader'

RSpec.describe Legion::CLI::Workflow do
  it 'is a Thor subcommand' do
    expect(described_class.superclass).to eq(Thor)
  end

  it 'defines install command' do
    expect(described_class.all_commands).to have_key('install')
  end

  it 'defines list command' do
    expect(described_class.all_commands).to have_key('list')
  end

  it 'defines uninstall command' do
    expect(described_class.all_commands).to have_key('uninstall')
  end

  it 'defines status command' do
    expect(described_class.all_commands).to have_key('status')
  end

  it 'keeps preview and withdrawal separate from installation' do
    expect(described_class.all_commands).to have_key('preview')
    expect(described_class.all_commands).to have_key('withdraw')
    revision = described_class.all_commands['withdraw'].options.values.find { |option| option.name.to_s.tr('-', '_') == 'expected_revision' }
    expect(revision).not_to be_nil
    expect(revision.required?).to be(true)
  end

  it 'routes preview through the existing read-only catalog connection without data setup' do
    require 'tempfile'
    cli = described_class.new([], { json: true })
    output = double('formatter', json: nil)
    loader = instance_double(Legion::Workflow::Loader, preview: { success: true, relationships: [] })
    allow(cli).to receive(:formatter).and_return(output)
    expect(cli).not_to receive(:with_data)
    expect(cli).to receive(:with_review_data).with(read_only: true, include_chain: true).and_yield
    expect(Legion::Data).not_to receive(:setup)
    allow(Legion::Workflow::Loader).to receive(:new).and_return(loader)
    Tempfile.create(['preview', '.yml']) do |file|
      file.write("name: readonly\nrelationships: []\n")
      file.flush
      cli.preview(file.path)
    end
    expect(loader).to have_received(:preview).with(manifest: a_kind_of(Legion::Workflow::Manifest), expected_revision: nil, activate: nil)
  end

  it 'emits the existing Loader status hash when JSON is inherited from the parent command' do
    cli = described_class.new([], { json: false })
    output = double('formatter', json: nil)
    result = { success: true, name: 'native-workflow', chain_id: 41, active: false, revision: 'a' * 64, relationships: [] }
    loader = instance_double(Legion::Workflow::Loader, status: result)
    allow(cli).to receive(:formatter).and_return(output)
    allow(cli).to receive(:parent_options).and_return(json: true)
    allow(Legion::Workflow::Loader).to receive(:new).and_return(loader)
    expect(cli).to receive(:with_data).and_yield

    cli.status('native-workflow')

    expect(output).to have_received(:json).with(result)
  end

  it 'defaults to list' do
    expect(described_class.default_command).to eq('list')
  end

  describe 'GAIA review history' do
    let(:cli) { described_class.new([], { history: true, no_color: true }) }
    let(:vote) { { review_task_id: 9, synapse_id: 3, proposal_id: 12, challenge_id: 7, verdict: 'support', grade: 'correct' } }
    let(:challenges) { [vote] }

    before do
      review = { task_id: 9, measured: true, check_count: 1, recovery_count: 0 }
      allow(Legion::Logging).to receive(:current_settings).and_return({ level: 'error' })
      allow(cli).to receive(:with_review_data).with(read_only: true) do
        { status: :enabled, evidence: :verified, reviews: [review], challenges: challenges, review_count: 1, challenge_count: challenges.size }
      end
    end

    it 'keeps the previous table when a companion has only a grade' do
      expect { cli.gaia_review }.to output(/VERDICT\s+GRADE.*support\s+correct/m).to_stdout
    end

    it 'labels the observed failure, a pending prediction and an older grade separately' do
      challenges << vote.merge(challenge_id: 8, predicted_outcome: 'failed', observed_outcome: 'failed')
      challenges << vote.merge(challenge_id: 9, predicted_outcome: 'failed', grade: nil)
      table = /PREDICTED\s+OBSERVED\s+GRADE.*support\s+unknown\s+unknown\s+correct.*support\s+failed\s+failed\s+correct.*support\s+failed\s+unknown\s+pending/m
      expect { cli.gaia_review }.to output(table).to_stdout
    end
  end
end
