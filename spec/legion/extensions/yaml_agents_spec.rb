# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'shellwords'

RSpec.describe 'Legion::Extensions YAML agent loading' do
  describe '.load_yaml_agents' do
    around do |example|
      previous = Legion::Extensions.instance_variable_get(:@load_yaml_agents)
      Legion::Extensions.instance_variable_set(:@load_yaml_agents, nil)
      example.run
    ensure
      Legion::Extensions.instance_variable_set(:@load_yaml_agents, previous)
    end

    context 'when agents directory exists' do
      let(:agents_dir) { Dir.mktmpdir }
      let(:agent_yaml) do
        {
          'name'    => 'test-yaml-agent',
          'version' => '1.0',
          'runner'  => {
            'functions' => [
              { 'name' => 'greet', 'type' => 'llm', 'prompt' => 'Hello {{name}}', 'model' => 'test' }
            ]
          }
        }
      end

      around { |example| Legion::Settings.with_overlay(agents: { directory: agents_dir }) { example.run } }

      before do
        require 'yaml'
        File.write(File.join(agents_dir, 'test.yaml'), YAML.dump(agent_yaml))
      end

      after { FileUtils.rm_rf(agents_dir) }

      it 'loads agent definitions and generates runner modules' do
        agents = Legion::Extensions.load_yaml_agents
        expect(agents).to be_an(Array)
        expect(agents.size).to eq(1)
        expect(agents.first[:name]).to eq('test-yaml-agent')
      end

      it 'generates a runner module with defined methods' do
        agents = Legion::Extensions.load_yaml_agents
        runner_mod = agents.first[:_runner_module]
        expect(runner_mod).to be_a(Module)

        instance = Object.new.extend(runner_mod)
        expect(instance).to respond_to(:greet)
      end
    end

    context 'when agents directory does not exist' do
      before do
        allow(Legion::Extensions).to receive(:default_agents_directory).and_return(nil)
      end

      it 'returns empty array' do
        expect(Legion::Extensions.load_yaml_agents).to eq([])
      end
    end
  end
  describe 'script runners' do
    def script_runner(command)
      definition = { runner: { functions: [{ name: :run, type: 'script', command: command }] } }
      Legion::Extensions.send(:generate_yaml_runner, definition)
    end

    it 'keeps invocation values out of authored shell syntax' do
      Dir.mktmpdir('yaml-script-input') do |dir|
        marker = File.join(dir, 'injected')
        payload = "$(touch #{Shellwords.escape(marker)})"
        runner = Object.new.extend(script_runner('/bin/cat'))

        result = runner.run(value: payload)

        expect(result[:success]).to be true
        expect(Legion::JSON.load(result[:stdout])[:value]).to eq(payload)
        expect(File.exist?(marker)).to be false
      end
    end

    it 'preserves authored home expansion and assignments' do
      runner = Object.new.extend(script_runner(%(FOO=expanded sh -c 'printf "%s:%s" "$FOO" ~')))

      result = runner.run

      expect(result[:success]).to be true
      expect(result[:stdout]).to include("expanded:#{Dir.home}")
    end

    it 'expands authored question-mark and character-class globs' do
      Dir.mktmpdir('yaml-script-glob') do |dir|
        paths = %w[item1.txt item2.txt].map { |name| File.join(dir, name) }
        (paths + [File.join(dir, 'item-long.txt')]).each { |path| File.write(path, 'fixture') }
        root = Shellwords.escape(dir)
        runner = Object.new.extend(script_runner("printf '%s\\n' #{root}/item?.txt #{root}/item[[:digit:]].txt"))

        result = runner.run

        expect(result[:success]).to be true
        expect(result[:stdout].lines(chomp: true)).to eq(paths + paths)
      end
    end

    it 'executes each authored line as a shell command' do
      runner = Object.new.extend(script_runner("printf 'first\\n'\nprintf 'second\\n'"))

      result = runner.run

      expect(result[:success]).to be true
      expect(result[:stdout]).to eq("first\nsecond\n")
    end

    it 'returns exit 127 for a missing executable' do
      runner = Object.new.extend(script_runner('legionio-command-that-does-not-exist'))

      result = runner.run

      expect(result).to include(success: false, exit_code: 127)
    end
  end
end
