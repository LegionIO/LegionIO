# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/chat_command'
require 'legion/cli/plan_command'
require 'legion/cli/connection'

RSpec.describe 'formatter initialization interrupts' do
  [Legion::CLI::Chat, Legion::CLI::Plan].each do |command_class|
    it "preserves an interrupt raised during #{command_class.name} formatter initialization" do
      command = command_class.new([], {})
      interruption = Interrupt.new('terminal interrupted')
      allow(command).to receive(:formatter).and_raise(interruption)
      allow(Legion::CLI::Connection).to receive(:shutdown)

      expect { command.interactive }.to raise_error(Interrupt) { |error| expect(error).to equal(interruption) }
      expect(Legion::CLI::Connection).not_to have_received(:shutdown)
    end
  end
end
