# frozen_string_literal: true

require 'spec_helper'

# Stub dependencies
unless defined?(Legion::DigitalWorker::Registry)
  module Legion
    module DigitalWorker
      module Registry
        class WorkerNotFound < StandardError; end
        class WorkerNotActive < StandardError; end
        class InsufficientConsent < StandardError; end
      end
    end
  end
end

RSpec.describe Legion::Ingress do
  let(:runner_class) { 'Legion::Test::Runners::Example' }
  let(:function) { :do_work }

  before do
    allow(Legion::Events).to receive(:emit)
    allow(Legion::Runner).to receive(:run).and_return({ success: true, status: 'task.completed' })
    if defined?(Legion::Rbac)
      allow(Legion::Rbac).to receive(:authorize_execution!)
      stub_const('Legion::Rbac::Principal', double(local_admin: double('Principal')))
    end
  end

  describe '.run' do
    it 'executes ordinary work when the optional package has only its version namespace' do
      runtime = stub_const('Legion::Rbac', Module.new)
      runtime.const_set(:VERSION, '0.0.0')
      expect(Legion::Runner).to receive(:run)
      expect(described_class.run(payload: {}, runner_class: runner_class, function: function)).to include(success: true)
    end

    it 'keeps a loaded native denial before runner execution' do
      runtime = stub_const('Legion::Rbac', Module.new)
      denial = Class.new(StandardError)
      principal = double('native principal')
      runtime.define_singleton_method(:authorize_execution!) { |**| raise denial, 'denied' }
      expect(runtime).to receive(:authorize_execution!).with(principal: principal, runner_class: runner_class, function: function.to_s).and_call_original
      expect(Legion::Runner).not_to receive(:run)
      expect { described_class.run(payload: {}, runner_class: runner_class, function: function, principal: principal) }.to raise_error(denial, 'denied')
    end

    [false, true].each do |local|
      it "preserves the subscription callback outside the payload when local execution is #{local}" do
        allow(described_class).to receive(:local_runner?).and_return(local)
        seen = []
        allow(Legion::Runner).to receive(:run) do |**options, &report|
          expect(options.values).not_to include(a_kind_of(Proc))
          report.call(error: nil, task_id: 88)
          { success: true }
        end
        described_class.run(payload: {}, runner_class: runner_class, function: function, source: 'amqp') { |**fields| seen << fields }
        expect(seen).to eq([{ error: nil, task_id: 88 }])
      end
    end

    context 'when a generic task targets a local operation' do
      let(:target) { Module.new }
      let(:runner_class) { 'ExampleOperations' }

      before do
        stub_const('ExampleOperations', target)
        allow(target).to receive(:definition_for).with(:do_work).and_return({ remote_invocable: false })
      end

      it 'checks the function opt-out before runner execution, including unregistered constants' do
        expect(Legion::Runner).not_to receive(:run)
        %w[api acp].each do |source|
          result = described_class.run(payload: {}, runner_class: runner_class, function: function, source: source)
          expect(result).to include(success: false, status: 'task.blocked')
          expect(result.dig(:error, :code)).to eq('local_only')
        end
      end

      it 'preserves public methods and internal calls to local jobs' do
        allow(target).to receive(:definition_for).with(:public_work).and_return({ remote_invocable: true })
        expect(Legion::Runner).to receive(:run).twice
        described_class.run(payload: {}, runner_class: runner_class, function: :public_work, source: :api)
        described_class.run(payload: {}, runner_class: runner_class, function: function, source: :cli)
      end
    end

    context 'without worker_id' do
      it 'does not call Registry.validate_execution!' do
        expect(Legion::DigitalWorker::Registry).not_to receive(:validate_execution!)
        described_class.run(payload: {}, runner_class: runner_class, function: function)
      end

      it 'proceeds to Runner.run' do
        expect(Legion::Runner).to receive(:run)
        described_class.run(payload: {}, runner_class: runner_class, function: function)
      end
    end

    context 'with worker_id and Registry defined' do
      it 'calls Registry.validate_execution! with the worker_id' do
        expect(Legion::DigitalWorker::Registry).to receive(:validate_execution!)
          .with(worker_id: 'dw-123', required_consent: nil)
        described_class.run(payload: { worker_id: 'dw-123' }, runner_class: runner_class, function: function)
      end

      it 'checks registration before execution' do
        call_order = []
        allow(Legion::DigitalWorker::Registry).to receive(:validate_execution!) { call_order << :registry }
        allow(Legion::Runner).to receive(:run) do
          call_order << :runner
          { success: true }
        end
        described_class.run(payload: { worker_id: 'dw-123' }, runner_class: runner_class, function: function)
        expect(call_order).to eq(%i[registry runner])
      end
    end

    context 'when worker is not registered' do
      before do
        allow(Legion::DigitalWorker::Registry).to receive(:validate_execution!)
          .and_raise(Legion::DigitalWorker::Registry::WorkerNotFound, 'no registered worker with id dw-999')
      end

      it 'returns a structured error' do
        result = described_class.run(payload: { worker_id: 'dw-999' }, runner_class: runner_class, function: function)
        expect(result[:success]).to be false
        expect(result[:status]).to eq('task.blocked')
        expect(result[:error][:code]).to eq('worker_not_found')
      end

      it 'does not call Runner.run' do
        expect(Legion::Runner).not_to receive(:run)
        described_class.run(payload: { worker_id: 'dw-999' }, runner_class: runner_class, function: function)
      end
    end

    context 'when worker is not active' do
      before do
        allow(Legion::DigitalWorker::Registry).to receive(:validate_execution!)
          .and_raise(Legion::DigitalWorker::Registry::WorkerNotActive, 'worker dw-456 is paused')
      end

      it 'returns a structured error with worker_not_active code' do
        result = described_class.run(payload: { worker_id: 'dw-456' }, runner_class: runner_class, function: function)
        expect(result[:success]).to be false
        expect(result[:error][:code]).to eq('worker_not_active')
      end
    end

    context 'when consent is insufficient' do
      before do
        allow(Legion::DigitalWorker::Registry).to receive(:validate_execution!)
          .and_raise(Legion::DigitalWorker::Registry::InsufficientConsent, 'consent too low')
      end

      it 'returns a structured error with insufficient_consent code' do
        result = described_class.run(
          payload: { worker_id: 'dw-789', required_consent: 'autonomous' },
          runner_class: runner_class, function: function
        )
        expect(result[:success]).to be false
        expect(result[:error][:code]).to eq('insufficient_consent')
      end
    end

    context 'with required_consent in payload' do
      it 'passes required_consent to validate_execution!' do
        expect(Legion::DigitalWorker::Registry).to receive(:validate_execution!)
          .with(worker_id: 'dw-123', required_consent: 'autonomous')
        described_class.run(
          payload: { worker_id: 'dw-123', required_consent: 'autonomous' },
          runner_class: runner_class, function: function
        )
      end
    end

    context 'input validation' do
      it 'rejects invalid runner_class format' do
        result = described_class.run(
          payload: {}, runner_class: '../../../etc/passwd', function: 'read', source: 'test'
        )
        expect(result[:success]).to be false
        expect(result[:error][:code]).to eq('invalid_runner_class')
      end

      it 'rejects invalid function format' do
        result = described_class.run(
          payload: {}, runner_class: 'Legion::Test::Runner',
          function: 'system("rm -rf /")', source: 'test'
        )
        expect(result[:success]).to be false
        expect(result[:error][:code]).to eq('invalid_function')
      end

      it 'accepts valid runner_class and function formats' do
        result = described_class.run(
          payload: {}, runner_class: 'Legion::Test::Runner', function: 'do_thing', source: 'test'
        )
        expect(result[:error]).to be_nil
      end
    end

    context 'when an extension handle is quiescing' do
      before do
        Legion::Extensions.reset_runtime_handles!
        Legion::Extensions.register_extension_handle('lex-example', state: :running, reload_state: :updating)
      end

      after { Legion::Extensions.reset_runtime_handles! }

      it 'blocks runner dispatch for that extension before Runner.run' do
        result = described_class.run(
          payload:      {},
          runner_class: 'Legion::Extensions::Example::Runners::Worker',
          function:     'do_work',
          source:       'test'
        )

        expect(result[:success]).to be false
        expect(result[:status]).to eq('task.blocked')
        expect(result[:error][:code]).to eq('extension_quiescing')
        expect(Legion::Runner).not_to have_received(:run)
      end
    end
  end
end
