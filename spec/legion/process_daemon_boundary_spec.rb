# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/start'

RSpec.describe Legion::CLI::Start do
  around do |example|
    previous = Legion::Process.quit_flag
    example.run
  ensure
    Legion::Process.quit_flag = previous
  end

  it 'initializes the service and its timers only in the detached process, in the launch directory' do
    cwd = Dir.pwd
    detached = false
    allow(::Process).to receive(:daemon) do |keep_directory|
      expect(keep_directory).to be(true)
      detached = true
    end
    allow(Legion::Settings).to receive(:load) { expect(detached).to be(true) }
    allow(Legion::Service).to receive(:new) do
      expect(detached).to be(true)
      expect(Dir.pwd).to eq(cwd)
      raise 'stop before opening listeners'
    end

    expect { described_class.run(daemonize: true) }.to raise_error(RuntimeError, 'stop before opening listeners')
  end

  it 'leaves foreground launch attached and propagates startup failures' do
    expect(::Process).not_to receive(:daemon)
    allow(Legion::Settings).to receive(:load).and_raise(IOError, 'cannot load configuration')
    expect { described_class.run(daemonize: false) }.to raise_error(IOError, 'cannot load configuration')
  end
end
