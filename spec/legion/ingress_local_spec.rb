# frozen_string_literal: true

require 'spec_helper'
require 'legion/ingress'
require 'legion/extensions'

RSpec.describe 'Ingress local dispatch' do
  let(:runner_module) do
    Module.new do
      def self.action(**args)
        { result: 'local', **args }
      end

      def self.capture_context(**)
        { context: Legion::Context.current_task_context }
      end
    end
  end

  describe '.local_runner?' do
    it 'returns true when runner is in local_tasks' do
      allow(Legion::Extensions).to receive(:local_tasks).and_return([
                                                                      { runner_module: runner_module, actor_name: 'test' }
                                                                    ])
      expect(Legion::Ingress.local_runner?(runner_module)).to be true
    end

    it 'returns false when runner is not in local_tasks' do
      allow(Legion::Extensions).to receive(:local_tasks).and_return([])
      expect(Legion::Ingress.local_runner?(runner_module)).to be false
    end

    it 'returns false when Extensions is not set up' do
      allow(Legion::Extensions).to receive(:local_tasks).and_return(nil)
      expect(Legion::Ingress.local_runner?(runner_module)).to be false
    end
  end

  describe '.run with local runner' do
    before do
      allow(Legion::Extensions).to receive(:local_tasks).and_return([
                                                                      { runner_module: runner_module, actor_name: 'test' }
                                                                    ])
    end

    it 'invokes the runner directly without AMQP' do
      # Use a named constant so Ingress validation and const_get work
      stub_const('TestLocalRunner', runner_module)
      allow(Legion::Extensions).to receive(:local_tasks).and_return([
                                                                      { runner_module: TestLocalRunner, actor_name: 'test' }
                                                                    ])

      result = Legion::Ingress.run(
        payload:      { key: 'value' },
        runner_class: 'TestLocalRunner',
        function:     'action',
        source:       'test'
      )
      expect(result).to include(
        success: true, status: 'task.completed', result: include(result: 'local', key: 'value')
      )
    end

    it 'retains only the verified API principal context through local Runner dispatch' do
      stub_const('TestLocalRunner', runner_module)
      allow(Legion::Extensions).to receive(:local_tasks).and_return([
                                                                      { runner_module: TestLocalRunner, actor_name: 'test' }
                                                                    ])
      verified = {
        principal_id:               'human:owner-key',
        principal_type:             :human,
        originating_principal_id:   'human:owner-key',
        originating_principal_type: :human,
        principal_source:           :jwt,
        principal_authenticated:    true
      }

      result = Legion::Ingress.run(
        payload:                  { principal_id: 'caller-supplied', tenant_id: 'caller-tenant' },
        runner_class:             'TestLocalRunner',
        function:                 'capture_context',
        source:                   'api',
        verified_request_context: verified,
        **verified
      )

      expect(result.dig(:result, :context)).to include(verified)
      expect(result.dig(:result, :context)).not_to have_key(:tenant_id)
    end

    it 'does not promote caller-supplied ownership fields without verified API context' do
      stub_const('TestLocalRunner', runner_module)
      allow(Legion::Extensions).to receive(:local_tasks).and_return([
                                                                      { runner_module: TestLocalRunner, actor_name: 'test' }
                                                                    ])

      result = Legion::Ingress.run(
        payload:      { principal_id: 'caller-supplied', principal_authenticated: true, principal_source: :jwt },
        runner_class: 'TestLocalRunner',
        function:     'capture_context',
        source:       'api'
      )

      context = result.dig(:result, :context)
      expect(context).not_to have_key(:principal_id)
      expect(context).not_to have_key(:principal_authenticated)
      expect(context).not_to have_key(:principal_source)
    end
  end
end
