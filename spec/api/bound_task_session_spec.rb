# frozen_string_literal: true

require 'spec_helper'
require 'legion/api'

RSpec.describe Legion::API::Routes::Tasks, 'native bound request context' do
  it 'uses middleware-verified identity/project and restores the previous session on failure' do
    request = Legion::Identity::Request.new(principal_id: 'person-one', canonical_name: 'person-one', kind: :human, source: :local)
    verified = request.for_project(name: 'chosen', bindings: [{ name: 'chosen', principal_id: 'person-one', project: 'portable-project' }])
    previous = Legion::Context::SessionContext.new(user_id: 'previous', metadata: { project: 'previous-project' })
    Legion::Context.with_session(previous) do
      expect do
        described_class.with_request_context(env: { 'legion.principal' => verified, 'project' => 'untrusted' }) do |metadata|
          expect(metadata).to include(principal_id: 'person-one', principal_type: :human)
          expect(Legion::Context.current_session.metadata).to eq(project: 'portable-project')
          expect(Legion::Context.session_metadata).not_to have_key(:project)
          raise 'fixture failure'
        end
      end.to raise_error(RuntimeError, 'fixture failure')
      expect(Legion::Context.current_session).to equal(previous)
    end
  end

  it 'does not invent a substitute identity when middleware supplies none' do
    previous = Legion::Context.current_session
    described_class.with_request_context(env: {}) do |metadata|
      expect(metadata).to eq({})
      expect(Legion::Context.current_session).to equal(previous)
    end
  end
end
