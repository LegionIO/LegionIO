# frozen_string_literal: true

require 'spec_helper'
require 'legion/process'
require 'concurrent/atomic/atomic_boolean'
require 'open3'
require 'rbconfig'
require 'timeout'

RSpec.describe Legion::Process do
  let(:options) { {} }
  let(:process) { described_class.new(options) }

  before do
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:debug)
  end

  after do
    described_class.quit_flag = nil
  end

  describe '#quit' do
    it 'returns false when AtomicBoolean is false' do
      process.instance_variable_set(:@quit, Concurrent::AtomicBoolean.new(false))
      expect(process.quit).to be false
    end

    it 'returns true when AtomicBoolean is true' do
      process.instance_variable_set(:@quit, Concurrent::AtomicBoolean.new(true))
      expect(process.quit).to be true
    end

    it 'falls back to false when not AtomicBoolean' do
      process.instance_variable_set(:@quit, nil)
      expect(process.quit).to be false
    end
  end

  describe '.quit_flag' do
    it 'is a class-level accessor' do
      flag = Concurrent::AtomicBoolean.new(false)
      described_class.quit_flag = flag
      expect(described_class.quit_flag).to eq flag
    end

    it 'can be signaled from external code' do
      flag = Concurrent::AtomicBoolean.new(false)
      described_class.quit_flag = flag
      described_class.quit_flag.make_true
      expect(flag.true?).to be true
    end
  end

  describe '#trap_signals' do
    it 'installs traps for SIGINT, SIGTERM, and SIGHUP' do
      process.instance_variable_set(:@quit, Concurrent::AtomicBoolean.new(false))
      expect { process.trap_signals }.not_to raise_error
    end
  end

  describe '#retrap_after_puma' do
    it 'spawns a persistent thread that re-registers signal traps' do
      process.instance_variable_set(:@quit, Concurrent::AtomicBoolean.new(false))
      process.retrap_after_puma
      thread = process.instance_variable_get(:@retrap_thread)
      expect(thread).to be_a(Thread)
      expect(thread).to be_alive
      thread.kill
    end
  end

  describe 'AtomicBoolean thread safety' do
    it 'handles concurrent make_true from multiple threads' do
      flag = Concurrent::AtomicBoolean.new(false)
      threads = 5.times.map { Thread.new { flag.make_true } }
      threads.each(&:join)
      expect(flag.true?).to be true
    end
  end

  describe 'bounded terminal shutdown' do
    let(:lib_path) { File.expand_path('../../lib', __dir__) }
    let(:probe_prefix) do
      <<~RUBY
        require 'legion/process'
        module Legion
          module Logging
            def self.info(*) = nil
            def self.warn(*) = nil
          end
          def self.shutdown
            STDOUT.puts('shutdown')
            STDOUT.flush
            sleep 60
          end
        end
      RUBY
    end

    it 'forces a nonzero exit when shutdown remains blocked past the grace period' do
      script = "#{probe_prefix}\n" \
               "process = Legion::Process.new(shutdown_timeout: 0.2)\n" \
               "process.run! { STDOUT.puts('ready'); STDOUT.flush }\n"

      Open3.popen3(RbConfig.ruby, '-I', lib_path, '-e', script) do |_input, output, _error, child|
        expect(Timeout.timeout(10) { output.gets }).to eq("ready\n")
        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        ::Process.kill('TERM', child.pid)
        status = Timeout.timeout(3) { child.value }

        expect(status.exitstatus).to eq(1)
        expect(::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started).to be < 2
      ensure
        begin
          ::Process.kill('KILL', child.pid) if child.alive?
        rescue Errno::ESRCH => e
          warn "Shutdown probe already exited: #{e.message}"
        end
        child.join(2)
      end
    end

    it 'escalates immediately on a second signal while shutdown is blocked' do
      script = "#{probe_prefix}\n" \
               "process = Legion::Process.new(shutdown_timeout: 5)\n" \
               "process.run! { STDOUT.puts('ready'); STDOUT.flush }\n"

      Open3.popen3(RbConfig.ruby, '-I', lib_path, '-e', script) do |_input, output, _error, child|
        expect(Timeout.timeout(10) { output.gets }).to eq("ready\n")
        ::Process.kill('TERM', child.pid)
        expect(Timeout.timeout(3) { output.gets }).to eq("shutdown\n")
        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        ::Process.kill('TERM', child.pid)
        status = Timeout.timeout(2) { child.value }

        expect(status.exitstatus).to eq(1)
        expect(::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started).to be < 1
      ensure
        begin
          ::Process.kill('KILL', child.pid) if child.alive?
        rescue Errno::ESRCH => e
          warn "Shutdown probe already exited: #{e.message}"
        end
        child.join(2)
      end
    end
  end
end
