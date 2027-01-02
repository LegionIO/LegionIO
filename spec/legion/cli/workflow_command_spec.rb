# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/workflow_command'
require 'legion/workflow/adoption_receipt'
require 'legion/workflow/manifest'
require 'legion/workflow/loader'
require 'tmpdir'
require 'tempfile'

RSpec.describe Legion::CLI::Workflow do
  def adopted_receipt(revision: 'a' * 64, before_active: false)
    before = {
      id: 41, chain_id: nil, trigger_id: 11, action_id: 12, name: 'gaia.workflow.review', conditions: '{"ready":true}',
      transformation: nil, engine: nil, delay: 0, allow_new_chains: true, active: before_active, status: 'inactive',
      relationship_type: 'synapse_review', options: '{"after_task_id":0}', debug: false
    }
    after = before.merge(chain_id: 2, relationship_type: 'chain', allow_new_chains: false, active: true, status: 'active')
    { success: true, chain_id: 2, relationship_ids: [41], definition_digest: 'b' * 64, revision: revision,
      active: true, adopted_before: [{ before: before, after: after }] }
  end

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
    expect(described_class.all_commands).to have_key('receipt_export')
    revision = described_class.all_commands['withdraw'].options.values.find { |option| option.name.to_s.tr('-', '_') == 'expected_revision' }
    receipt = described_class.all_commands['withdraw'].options.values.find { |option| option.name.to_s.tr('-', '_') == 'adopted_before_file' }
    expect(revision).not_to be_nil
    expect(revision.required?).to be(true)
    expect(receipt).not_to be_nil
  end

  it 'passes one validated inactive-adoption receipt to the native Loader withdrawal' do
    revision = 'a' * 64
    receipt = adopted_receipt(revision: 'b' * 64)
    result = { success: true, chain_id: 2, relationship_ids: [41], restored_relationship_ids: [41], revision: 'c' * 64, active: false }
    output = double('formatter', json: nil)
    loader = instance_double(Legion::Workflow::Loader, status: { success: true, chain_id: 2, revision: revision }, withdraw: result)
    allow(Legion::Workflow::Loader).to receive(:new).and_return(loader)

    Tempfile.create(['adopted-before', '.json']) do |file|
      file.write(Legion::JSON.dump(receipt))
      file.flush
      cli = described_class.new([], { expected_revision: revision, adopted_before_file: file.path, json: true })
      allow(cli).to receive(:formatter).and_return(output)
      allow(cli).to receive(:with_data).and_yield
      cli.withdraw('native-workflow')
    end

    expect(loader).to have_received(:withdraw).with(name: 'native-workflow', expected_revision: revision,
                                                    adopted_before: receipt[:adopted_before])
    expect(output).to have_received(:json).with(result)
  end

  it 'refuses an active legacy preimage before calling the Loader withdrawal' do
    revision = 'a' * 64
    loader = instance_double(Legion::Workflow::Loader, status: { success: true, chain_id: 2, revision: revision })

    Tempfile.create(['adopted-before', '.json']) do |file|
      file.write(Legion::JSON.dump(adopted_receipt(revision: revision, before_active: true)))
      file.flush
      cli = described_class.new([], { expected_revision: revision, adopted_before_file: file.path })
      expect { cli.send(:adopted_before_from_file, name: 'native-workflow', loader: loader) }
        .to raise_error(Legion::CLI::Error, /installed relationship rows/)
    end
  end

  it 'refuses a receipt when the current pause revision is stale' do
    revision = 'a' * 64
    receipt = adopted_receipt(revision: 'b' * 64)
    loader = instance_double(Legion::Workflow::Loader, status: { success: true, chain_id: 2, revision: 'c' * 64 })

    Tempfile.create(['adopted-before', '.json']) do |file|
      file.write(Legion::JSON.dump(receipt))
      file.flush
      cli = described_class.new([], { expected_revision: revision, adopted_before_file: file.path })
      expect { cli.send(:adopted_before_from_file, name: 'native-workflow', loader: loader) }
        .to raise_error(Legion::CLI::Error, /current workflow revision/)
    end
  end

  it 'exports a validated Formatter receipt through a read-only Loader check' do
    detail = File.expand_path('../../fixtures/workflow/gaia_review_receipt_detail.txt', __dir__)
    receipt = Legion::Workflow::AdoptionReceipt.load_detail_file(path: detail)
    validation = { success: true, chain_id: 2, relationship_ids: [41], revision: receipt[:revision], receipt: receipt }
    output = double('formatter', json: nil)
    loader = instance_double(Legion::Workflow::Loader, validate_adopted_receipt: validation)
    allow(Legion::Workflow::Loader).to receive(:new).and_return(loader)

    Dir.mktmpdir do |directory|
      exported = File.join(directory, 'receipt.json')
      cli = described_class.new([], { expected_revision: receipt[:revision], from_detail: detail, output: exported, json: true })
      allow(cli).to receive(:formatter).and_return(output)
      expect(cli).to receive(:with_review_data).with(read_only: true, include_chain: true).and_yield

      cli.receipt_export('gaia.workflow.review')

      expect(loader).to have_received(:validate_adopted_receipt).with(name: 'gaia.workflow.review', expected_revision: receipt[:revision], receipt: receipt)
      expect(Legion::JSON.load(File.read(exported))).to eq(receipt)
      expect(File.stat(exported).mode & 0o777).to eq(0o600)
    end
    expect(output).to have_received(:json).with(include(success: true, chain_id: 2, relationship_ids: [41], revision: receipt[:revision]))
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
end
