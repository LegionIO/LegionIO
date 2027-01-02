# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/actors/poll'

RSpec.describe Legion::Extensions::Actors::Poll do
  it 'accepts both a positional payload and keyword callbacks' do
    actor = described_class.allocate
    logger = double('poll logger', warn: nil)
    allow(actor).to receive(:log).and_return(logger)
    actor.action({ event: 'sample' })
    actor.action(event: 'sample')
    expect(logger).to have_received(:warn).twice
  end
end
