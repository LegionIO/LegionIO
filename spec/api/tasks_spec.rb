# frozen_string_literal: true

require_relative 'api_spec_helper'

RSpec.describe 'Tasks API' do
  include Rack::Test::Methods

  def app = Legion::API

  before(:all) { ApiSpecSetup.configure_settings }

  describe 'collection routes' do
    it 'GET /api/tasks returns 503 when data is not connected' do
      get '/api/tasks'
      expect(last_response.status).to eq(503)
    end

    it 'POST /api/tasks returns 422 when runner_class is missing' do
      post '/api/tasks', Legion::JSON.dump({ function: 'test' }), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(422)
      expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('missing_field')
    end

    it 'POST /api/tasks returns 422 when function is missing' do
      post '/api/tasks', Legion::JSON.dump({ runner_class: 'SomeRunner' }), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(422)
      expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('missing_field')
    end

    it 'POST /api/tasks returns a non-success status and false result for an explicit runner failure' do
      allow(Legion::Ingress).to receive(:run).and_return(
        { success: false, status: 'task.failed', result: nil }
      )

      post '/api/tasks', Legion::JSON.dump(
        { runner_class: 'Legion::Test::Runner', function: 'run', generate_task: false }
      ), 'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(422)
      expect(Legion::JSON.load(last_response.body)[:data]).to include(success: false, status: 'task.failed')
    end

    it 'POST /api/tasks reports a runner-body NameError as an execution error' do
      allow(Legion::Ingress).to receive(:run).and_raise(NameError, 'body constant missing')

      post '/api/tasks', Legion::JSON.dump(
        { runner_class: 'Legion::Test::Runner', function: 'run', generate_task: false }
      ), 'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(500)
      expect(Legion::JSON.load(last_response.body)[:error][:code]).to eq('execution_error')
    end
  end

  describe 'registered local runner outcomes' do
    let(:local_runner) do
      Module.new do
        def self.nil_result(**)
          nil
        end

        def self.array_result(**)
          %w[alice bob]
        end

        def self.scalar_result(**)
          'operation complete'
        end

        def self.failed_result(**)
          { success: false, error: { message: 'operation denied' } }
        end

        def self.blocked_result(**)
          { success: false, status: 'task.blocked', error: { message: 'not allowed' } }
        end

        def self.exception_result(**)
          { success: false, status: 'task.exception', error: { message: 'runner exception' } }
        end

        def self.timeout_result(**)
          { success: false, status: 'timeout', error: { code: 504, message: 'deadline exceeded' } }
        end

        def self.numeric_failure(**)
          { success: false, status: 503, error: { code: 503, message: 'backend unavailable' } }
        end
      end
    end

    before do
      stub_const('Legion::Extensions::LocalOutcome::Runners::Actions', local_runner)
      allow(Legion::Extensions).to receive(:local_tasks).and_return([{ runner_module: local_runner }])
      Legion::Ingress.reset_runner_cache!
      hide_const('Legion::Rbac') if defined?(Legion::Rbac)
      expect(Legion::Runner::Status).not_to receive(:generate_task_id)
      expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)
    end

    after { Legion::Ingress.reset_runner_cache! }

    %i[nil_result array_result scalar_result].each do |function|
      it "preserves the raw #{function} result through Ingress and Rack" do
        post '/api/tasks', Legion::JSON.dump(
          { runner_class: 'Legion::Extensions::LocalOutcome::Runners::Actions', function: function.to_s,
            generate_task: true, check_subtask: true }
        ), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(201)
        result = Legion::JSON.load(last_response.body)[:data]
        expected = { nil_result: nil, array_result: %w[alice bob], scalar_result: 'operation complete' }.fetch(function)
        expect(result).to include(success: true, status: 'task.completed', result: expected)
      end
    end

    it 'preserves a failed result without wrapping it as successful' do
      post '/api/tasks', Legion::JSON.dump(
        { runner_class: 'Legion::Extensions::LocalOutcome::Runners::Actions', function: 'failed_result',
          generate_task: true, check_subtask: true }
      ), 'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(422)
      result = Legion::JSON.load(last_response.body)[:data]
      expect(result).to include(success: false, status: 'task.failed')
      expect(result[:result][:error][:message]).to eq('operation denied')
    end

    {
      blocked_result:   [403, 'task.blocked'],
      exception_result: [500, 'task.exception'],
      timeout_result:   [504, 'timeout'],
      numeric_failure:  [503, 503]
    }.each do |function, (http_status, status)|
      it "preserves the #{function} outcome through Ingress and Rack" do
        post '/api/tasks', Legion::JSON.dump(
          { runner_class: 'Legion::Extensions::LocalOutcome::Runners::Actions', function: function.to_s,
            generate_task: true, check_subtask: true }
        ), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(http_status)
        result = Legion::JSON.load(last_response.body)[:data]
        expect(result).to include(success: false, status: status)
        expect(result[:result][:error][:message]).to be_a(String)
      end
    end
  end

  describe 'member routes' do
    it 'GET /api/tasks/:id returns 503 when data is not connected' do
      get '/api/tasks/1'
      expect(last_response.status).to eq(503)
    end

    it 'DELETE /api/tasks/:id returns 503 when data is not connected' do
      delete '/api/tasks/1'
      expect(last_response.status).to eq(503)
    end

    it 'GET /api/tasks/:id/logs returns 503 when data is not connected' do
      get '/api/tasks/1/logs'
      expect(last_response.status).to eq(503)
    end
  end
end
