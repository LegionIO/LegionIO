# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/actors/base'
require 'legion/runner'

RSpec.describe Legion::Extensions::Actors::Base do
  def build_actor(declared: {})
    klass = Class.new do
      include Legion::Extensions::Actors::Base

      def runner_class
        'Legion::Spec::Runners::Fake'
      end
    end
    klass.define_method(:function) { declared[:function] } if declared.key?(:function)
    klass.define_method(:runner_function) { declared[:runner_function] } if declared.key?(:runner_function)
    klass
  end

  def stubbed_runs
    runs = []
    allow(Legion::Runner).to receive(:run) { |**kw|
      runs << kw
      {}
    }
    runs
  end

  it 'dispatches the declared function' do
    runs = stubbed_runs
    build_actor(declared: { function: 'f' }).new.runner
    expect(runs.first[:function]).to eq('f')
  end

  it 'falls back to runner_function when function is not declared' do
    runs = stubbed_runs
    build_actor(declared: { runner_function: 'rf' }).new.runner
    expect(runs.first[:function]).to eq('rf')
  end

  it 'prefers function when both are declared' do
    runs = stubbed_runs
    build_actor(declared: { function: 'f', runner_function: 'rf' }).new.runner
    expect(runs.first[:function]).to eq('f')
  end

  it 'passes nil through when neither is declared so Runner raises as before' do
    runs = stubbed_runs
    build_actor.new.runner
    expect(runs.first[:function]).to be_nil
  end

  it 'passes the actor args to Runner.run' do
    runs = stubbed_runs
    klass = build_actor(declared: { function: 'f' })
    klass.define_method(:args) { { monitors: %w[m1 m2] } }
    klass.new.runner
    expect(runs.first[:args]).to eq(monitors: %w[m1 m2])
  end

  it 'passes an empty args hash when the actor declares none' do
    runs = stubbed_runs
    build_actor(declared: { function: 'f' }).new.runner
    expect(runs.first[:args]).to eq({})
  end

  it 'sets the once-warn flag on the class when the fallback is used' do
    # Assert the once-guard flag rather than mocking Legion::Logging: a class-level
    # logging mock would also intercept the async logging writer thread, which
    # consumes deferred entries out-of-band and must never see spec doubles.
    stubbed_runs
    klass = build_actor(declared: { runner_function: 'rf' })
    klass.new.runner
    expect(klass.instance_variable_get(:@runner_function_fallback_warned)).to be(true)
    klass.new.runner
    expect(klass.instance_variable_get(:@runner_function_fallback_warned)).to be(true)
  end
end
