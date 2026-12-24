# frozen_string_literal: true

require 'spec_helper'
require 'legion/workflow/github_eval'

RSpec.describe Legion::Workflow::GithubEval do
  subject(:installer) { described_class.new(mode: :enable, dry_run: true) }

  def activation_error(name:, requirement: nil)
    Gem::LoadError.new('already activated').tap do |error|
      error.name = name
      error.requirement = requirement
    end
  end

  it 'reports the minimum for an already active scheduler before touching the database' do
    error = activation_error(name: 'lex-scheduler')
    expect(installer).to receive(:gem).with('lex-scheduler', '>= 0.4.2').and_raise(error)

    expect { installer.call }.to raise_error(Legion::Workflow::GithubEval::Conflict, 'Install the required workflow dependency lex-scheduler >= 0.4.2')
  end

  it 'reports the stricter scheduler requirement for a stale poll' do
    error = activation_error(name: 'lex-scheduler')
    expect(installer).to receive(:gem).with('lex-github', '>= 0.3.11').and_return(true)
    expect(installer).to receive(:gem).with('lex-scheduler', '>= 0.4.3').and_raise(error)

    expect { installer.send(:configured_overlap, policy: { overlap_policy: 'allow_one_stale' }) }
      .to raise_error(Legion::Workflow::GithubEval::Conflict, 'Install lex-scheduler >= 0.4.3 for allow_one_stale')
  end

  it 'preserves the name and version reported for a missing transitive dependency' do
    error = activation_error(name: 'fugit', requirement: Gem::Requirement.new('>= 1.9'))
    expect(installer).to receive(:gem).with('lex-scheduler', '>= 0.4.2').and_raise(error)

    expect { installer.call }.to raise_error(Legion::Workflow::GithubEval::Conflict, 'Install the required workflow dependency fugit >= 1.9')
  end
end
