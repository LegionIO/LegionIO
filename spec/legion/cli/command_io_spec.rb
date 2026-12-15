# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli'
require 'legion/cli/interactive'
require 'legion/cli/chat_command'
require 'legion/cli/plan_command'
require 'legion/cli/chat/memory_store'
require 'stringio'
require 'tmpdir'

RSpec.describe Legion::CLI::Command do
  it 'renders root JSON output only to the supplied output stream' do
    stream = StringIO.new

    expect do
      Legion::CLI::Main.start(%w[version --json], output: stream)
    end.not_to output.to_stdout

    expect(::JSON.parse(stream.string)).to include('version' => Legion::VERSION, 'ruby' => RUBY_VERSION)
  end

  it 'propagates the output stream through nested command help' do
    stream = StringIO.new

    expect do
      Legion::CLI::Main.start(%w[ai memory help], output: stream)
    end.not_to output.to_stdout

    expect(stream.string).to include('clear', 'forget', 'search')
  end

  it 'preserves the output stream through an explicit child command start' do
    stub_const('ARGV', [])
    stream = StringIO.new

    expect do
      Legion::CLI::Interactive.start(['version'], output: stream)
    end.not_to output.to_stdout

    expect(stream.string).to include(Legion::VERSION)
  end

  it 'keeps Thor command errors separate from normal output' do
    stream = StringIO.new
    errors = StringIO.new

    expect do
      Legion::CLI::Main.start(['unknown-io-test-command'], output: stream, error_output: errors)
    end.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }

    expect(stream.string).to be_empty
    expect(errors.string).to include('unknown-io-test-command')
  end

  [Legion::CLI::Chat, Legion::CLI::Plan].each do |command_class|
    it "preserves an interrupt during #{command_class.name} formatter initialization" do
      stream = StringIO.new
      command = command_class.new([], {}, output: stream)
      interruption = Interrupt.new('terminal interrupted')
      allow(stream).to receive(:tty?).and_raise(interruption)

      expect { command.interactive }.to raise_error(Interrupt) { |error| expect(error).to equal(interruption) }
      expect(stream.string).to be_empty
    end
  end

  it 'reads nested command confirmations without sharing process input or prompt output' do
    Dir.mktmpdir('legion-cli-memory-io') do |directory|
      path = Legion::CLI::Chat::MemoryStore.project_path(directory)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "# Project Memory\n- retained entry\n")
      stream = StringIO.new
      errors = StringIO.new
      decline = StringIO.new("n\n")
      accept = StringIO.new("yes\n")

      Dir.chdir(directory) do
        Legion::CLI::Main.start(%w[ai memory clear], input: decline, output: stream, error_output: errors)
        expect(File.read(path)).to include('retained entry')
        expect(decline.eof?).to be(true)
        expect(stream.string).to be_empty
        expect(errors.string).to eq('Clear all project memory? [y/n] ')

        Legion::CLI::Main.start(%w[ai memory clear], input: accept, output: stream, error_output: errors)
      end

      expect(File.exist?(path)).to be(false)
      expect(accept.eof?).to be(true)
      expect(stream.string).to include('Project memory cleared.')
      expect(errors.string).not_to include('Project memory cleared.')
    end
  end
end

RSpec.describe Legion::CLI::StreamShell do
  it 'keeps filtered prompts and retry messages on the supplied streams' do
    stream = StringIO.new
    errors = StringIO.new
    shell = described_class.new(input: StringIO.new("invalid\ny\n"), output: stream, error_output: errors)

    expect(shell.ask('Continue?', limited_to: %w[y n])).to eq('y')
    expect(stream.string).to include('Continue?', 'Your response must be one of: [y, n]')
    expect(errors.string).to be_empty
  end

  it 'uses the prompt default for an empty injected response' do
    stream = StringIO.new
    shell = described_class.new(input: StringIO.new("\n"), output: stream)

    expect(shell.ask('Profile?', default: 'local')).to eq('local')
    expect(stream.string).to include('Profile?', '(local)')
  end
end
