# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli'
require 'legion/provider'

RSpec.describe Legion::CLI::Main do
  describe 'start option metadata' do
    it 'does not hard-default log_level, so settings or explicit CLI values can win' do
      expect(described_class.commands['start'].options[:log_level].default).to be_nil
    end
  end

  describe '.start' do
    def capture_help(*args)
      out = StringIO.new
      err = StringIO.new
      original_stdout = $stdout
      original_stderr = $stderr
      $stdout = out
      $stderr = err
      begin
        described_class.start(args)
      rescue SystemExit => e
        expect(e.success?).to be(true)
      end
      [out.string, err.string]
    ensure
      $stdout = original_stdout
      $stderr = original_stderr
    end

    it 'shows start help when invoked as help start' do
      stdout, stderr = capture_help('help', 'start')

      expect(stderr).to eq('')
      expect(stdout).to include('Usage:')
      expect(stdout).to match(/^\s*\S+\s+start$/)
      expect(stdout).to include('--log-level=LOG_LEVEL')
      expect(stdout).to include('--http-port=N')
    end

    it 'normalizes start --help to the same help output' do
      help_stdout, = capture_help('help', 'start')
      dash_help_stdout, dash_help_stderr = capture_help('start', '--help')

      expect(dash_help_stderr).to eq('')
      expect(dash_help_stdout).to eq(help_stdout)
    end

    it 'materializes the selected Synapse gaia-review command after the Host binding retires' do
      stdout, stderr = capture_help('workflow', 'gaia-review', 'help', 'enable')

      owner = Legion::Extensions::Synapse::CLI::GaiaReview
      expect(Legion::CLI::Workflow.subcommand_classes['gaia_review']).to equal(owner)
      expect(owner.all_commands.fetch('gaia_review').options).to include(:chain_id, :relationship_ids, :expected_revision)

      require 'legion/workflow/gaia_review'
      expect(Legion::Workflow::GaiaReview).to equal(Legion::Extensions::Synapse::Workflow::GaiaReview)
      expect(stderr).to eq('')
      expect(stdout).to include('--dry-run', '--expected-revision', '--chain-id', '--relationship-ids')
    end
  end
end

RSpec.describe Legion::CLI, '.register_library_commands' do
  let(:root) { stub_const('Legion::CLI::Main', Class.new(Thor)) }
  let(:commands) do
    stub_const('LibraryCommands', Class.new(Thor) do
      desc 'status', 'Read library status'
      def status(**) = { success: true }
    end)
  end
  let(:descriptor) { { path: [+'example'], command_class: commands, description: 'Example library' } }

  before do
    specs = %w[example another].to_h do |name|
      [name, Gem::Specification.new do |spec|
        spec.name = name
        spec.version = '1.0.0'
      end]
    end
    allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge(specs))
  end

  around do |example|
    previous = %i[@library_commands @library_command_bindings].to_h { |key| [key, described_class.instance_variable_get(key)] }
    previous.each_key { |key| described_class.instance_variable_set(key, {}) }
    example.run
  ensure
    previous.each { |key, value| described_class.instance_variable_set(key, value) }
  end

  it 'copies fixed descriptors, registers once and leaves help independent of provider boot' do
    root
    expect(Legion::Provider::Registry).not_to receive(:boot!)
    result = described_class.register_library_commands(gem_name: 'example', commands: [descriptor])
    expect(result).to include(success: true, dormant: [], unavailable: [])
    descriptor[:path].first.replace('changed')
    described_class.register_library_commands(gem_name: 'example', commands: [{ path: ['example'], command_class: commands,
                                                                              description: 'Example library' }])
    expect(root.subcommands.count('example')).to eq(1)
    expect(root.subcommand_classes['example']).to equal(commands)
    expect { root.start(%w[example help]) }.to output(/Read library status/).to_stdout
  end

  it 'keeps an exact host command authoritative until its retirement and rejects competing owners' do
    root.desc('example', 'Legacy host operation')
    root.class_eval { def example(**) = { success: true } }
    expect(described_class.register_library_commands(gem_name: 'example', commands: [descriptor])).to include(dormant: [['example']])
    expect(root.subcommand_classes).not_to have_key('example')
    expect { described_class.register_library_commands(gem_name: 'another', commands: [descriptor]) }
      .to raise_error(Legion::CLI::LibraryCommandConflict)

    root.remove_command(:example)
    expect(described_class.register_library_commands(gem_name: 'example', commands: [descriptor])).to include(dormant: [])
    expect(root.subcommand_classes['example']).to equal(commands)
  end

  it 'reports a missing parent without loading a path or booting a service' do
    root
    descriptor[:path] = %w[absent example]
    expect(described_class.register_library_commands(gem_name: 'example', commands: [descriptor]))
      .to include(success: false, unavailable: [%w[absent example]])
  end

  it 'refuses another library claiming the same native target through a Thor alias' do
    root.map('alias' => 'example')
    described_class.register_library_commands(gem_name: 'example', commands: [descriptor])
    descriptor[:path] = ['alias']
    expect { described_class.register_library_commands(gem_name: 'another', commands: [descriptor]) }
      .to raise_error(Legion::CLI::LibraryCommandConflict)
    expect(root.subcommands.count('example')).to eq(1)
  end

  it 'registers parent descriptors before children regardless of batch order' do
    root
    child = stub_const('LibraryDetailCommands', Class.new(Thor))
    nested = { path: %w[example detail], command_class: child, description: 'Read details' }
    expect(described_class.register_library_commands(gem_name: 'example', commands: [nested, descriptor]))
      .to include(success: true, unavailable: [])
    expect(root.subcommand_classes['example']).to equal(commands)
    expect(commands.subcommand_classes['detail']).to equal(child)
  end

  it 'reports a missing selected gem owner without installing its command' do
    root
    expect(described_class.register_library_commands(gem_name: 'missing-library', commands: [descriptor]))
      .to include(success: false, unavailable: [%w[example]])
    expect(root.subcommand_classes).not_to have_key('example')
  end
end
