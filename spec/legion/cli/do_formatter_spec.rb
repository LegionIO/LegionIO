# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'legion/cli'
require 'legion/cli/do_command'
require 'legion/json'

RSpec.describe Legion::CLI::DoCommand, 'real command output' do
  before do
    allow(described_class).to receive(:try_daemon).and_return(nil)
    allow(described_class).to receive(:try_in_process).and_return(nil)
    allow(described_class).to receive(:try_llm_classify).and_return(nil)
    expect(Legion::CLI::ErrorForwarder).not_to receive(:forward_error)
  end

  # Thor builds the same formatter used by exe/legionio. Keep real exits
  # inside the example so a usage error cannot end the suite.
  def invoke(intent: 'synthetic request', json: false)
    args = ['do', intent, '--no-color']
    args << '--json' if json
    Legion::CLI::Main.start(args)
    0
  rescue SystemExit => e
    e.status
  end

  it 'keeps settings startup diagnostics out of the JSON error in a fresh process' do
    Dir.mktmpdir do |dir|
      env = { 'HOME' => dir, 'TMPDIR' => dir, 'LEGION_SETTINGS_DIRS' => dir, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      executable = File.expand_path('../../../exe/legionio', __dir__)
      out, err, status = Open3.capture3(env, RbConfig.ruby, executable, 'do', 'no matching synthetic item', '--json', chdir: dir)
      expect(status.exitstatus).to eq(1), err
      expect(out).to eq("#{Legion::JSON.dump({ error: true, message: 'No matching tool found' })}\n")
    end
  end

  it 'reaches the first route and renders the dispatched task' do
    allow(described_class).to receive(:try_daemon).and_return({ data: { id: 9 } })
    expect { expect(invoke).to eq(0) }.to output(/Task dispatched.*id:\s*9/m).to_stdout
    expect(described_class).to have_received(:try_daemon).once
    expect(described_class).not_to have_received(:try_in_process)
    expect(described_class).not_to have_received(:try_llm_classify)
  end

  it 'prints the no-match error and service CLI extension hint before exiting' do
    expect { expect(invoke).to eq(1) }.to output(/No matching tool found.*legionio lex list/m).to_stdout
  end

  it 'prints exactly one JSON error for an unmatched request' do
    expected = Legion::JSON.dump({ error: true, message: 'No matching tool found' })
    expect { expect(invoke(json: true)).to eq(1) }.to output("#{expected}\n").to_stdout
  end

  it 'prints the service executable in the usage and exits before any route' do
    expect { expect(invoke(intent: '  ')).to eq(1) }.to output(/Usage: legionio do "describe what you want"/).to_stdout
    expect(described_class).not_to have_received(:try_daemon)
    expect(described_class).not_to have_received(:try_in_process)
    expect(described_class).not_to have_received(:try_llm_classify)
  end

  [{ data: { id: 9 } }, { matched: 'fixture.sample', result: false }, { error: 'fixture failed' }, 'queued', 42, ['item']].each do |result|
    it "writes just the JSON result for #{result.inspect}" do
      allow(described_class).to receive(:try_daemon).and_return(result)
      expect { expect(invoke(json: true)).to eq(0) }.to output("#{Legion::JSON.dump(result)}\n").to_stdout
    end
  end

  ['queued', 42, ['item']].each do |value|
    it "prints scalar or list values for #{value.inspect} in the dispatch and fallback paths" do
      allow(described_class).to receive(:try_daemon).and_return({ data: value }, value)
      label = Regexp.escape(Array(value).first.to_s)
      expect { expect(invoke).to eq(0) }.to output(/Task dispatched.*#{label}/m).to_stdout
      expect { expect(invoke).to eq(0) }.to output(/Done.*#{label}/m).to_stdout
    end
  end

  [{ error: { message: 'fixture failed' } }, { error: 'fixture failed' }, { error: true, message: 'fixture failed' }].each do |result|
    it "preserves a readable failure for #{result.inspect}" do
      allow(described_class).to receive(:try_daemon).and_return(result)
      expect { expect(invoke).to eq(0) }.to output(/fixture failed/).to_stdout
    end
  end

  it 'preserves the JSON usage object without trying to route' do
    expected = Legion::JSON.dump({ error: true, message: 'Usage: legionio do "describe what you want"' })
    expect { expect(invoke(intent: ' ', json: true)).to eq(1) }.to output("#{expected}\n").to_stdout
    expect(described_class).not_to have_received(:try_daemon)
  end

  it 'renders a message-less error flag without assuming a nested response' do
    allow(described_class).to receive(:try_daemon).and_return({ error: true })
    expect { expect(invoke).to eq(0) }.to output(/Tool execution failed/).to_stdout
  end

  it 'keeps the original detail fields and order for task, local and generic hashes' do
    result = { status: 'queued', visible: false }
    allow(described_class).to receive(:try_daemon).and_return({ data: result }, result, nil)
    allow(described_class).to receive(:try_in_process).and_return(result.merge(matched: 'fixture.sample'))
    ['Task dispatched', 'Done', 'Matched: fixture.sample'].each do |label|
      expected = /#{Regexp.escape(label)}\s+status\s*:\s*queued\s+visible:\s*no\s*\z/
      expect { expect(invoke).to eq(0) }.to output(expected).to_stdout
    end
  end

  it 'propagates a route exception without trying a different route' do
    allow(described_class).to receive(:try_daemon).and_raise(TypeError, 'fixture error')
    expect { invoke(json: true) }.to raise_error(TypeError, 'fixture error')
    expect(described_class).not_to have_received(:try_in_process)
    expect(described_class).not_to have_received(:try_llm_classify)
  end

  it 'renders a normalized local tool error as text without treating the string as a nested object' do
    result = described_class.send(:normalize_in_process_result, { error: true, message: 'fixture failed' }, 'fixture.sample')
    allow(described_class).to receive(:try_in_process).and_return(result)
    expect { invoke }.to output(/fixture failed/).to_stdout
  end
end
