# frozen_string_literal: true

require 'spec_helper'
require 'timeout'
require 'securerandom'
require 'legion/cluster/lock'
require 'legion/cluster/leader'

RSpec.describe Legion::Cluster::Leader do
  subject(:leader) { described_class.new }

  describe '#initialize' do
    it 'starts not as leader' do
      expect(leader.is_leader).to be false
    end

    it 'assigns a node_id' do
      expect(leader.node_id).not_to be_nil
    end

    it 'accepts a custom node_id' do
      custom = described_class.new(node_id: 'my-node')
      expect(custom.node_id).to eq('my-node')
    end
  end

  describe '#leader?' do
    it 'returns false initially' do
      expect(leader.leader?).to be false
    end
  end

  describe '#node_id' do
    it 'is set to a non-empty string' do
      expect(leader.node_id).to be_a(String)
      expect(leader.node_id).not_to be_empty
    end

    it 'is unique across instances by default' do
      other = described_class.new
      expect(leader.node_id).not_to eq(other.node_id)
    end
  end

  describe '#stop' do
    it 'is safe to call when not started' do
      expect { leader.stop }.not_to raise_error
    end

    it 'does not call resign when not a leader' do
      allow(Legion::Cluster::Lock).to receive(:release)
      leader.stop
      expect(Legion::Cluster::Lock).not_to have_received(:release)
    end
  end

  describe '#start and #stop lifecycle' do
    before do
      allow(Legion::Cluster::Lock).to receive(:acquire).and_return(false)
      allow(Legion::Cluster::Lock).to receive(:release)
    end

    it 'does not replace an active heartbeat thread when started twice' do
      first_thread = leader.start

      expect(leader.start).to equal(first_thread)
    ensure
      leader.stop
    end

    it 'starts a heartbeat thread' do
      leader.start
      expect(leader.instance_variable_get(:@heartbeat_thread)).not_to be_nil
      leader.stop
    end

    it 'sets running to false after stop' do
      leader.start
      leader.stop
      expect(leader.instance_variable_get(:@running)).to be false
    end
  end

  it 'retains the heartbeat owner when stop times out during lock acquisition' do
    entered = Queue.new
    release = Queue.new
    allow(Legion::Cluster::Lock).to receive(:acquire) do
      entered << true
      release.pop
      true
    end
    allow(Legion::Cluster::Lock).to receive(:release)

    thread = leader.start
    expect(Timeout.timeout(2) { entered.pop }).to be true
    expect(leader.stop(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 0.01)).to be false
    expect(leader.instance_variable_get(:@heartbeat_thread)).to equal(thread)
    expect(leader.start).to equal(thread)

    release << true
    expect(thread.join(2)).to eq(thread)
    expect(leader.stop).to be true
    expect(leader.leader?).to be false
    expect(Legion::Cluster::Lock).to have_received(:release)
  ensure
    release&.<< true
    thread&.join(2)
  end

  describe 'election logic' do
    it 'becomes leader when lock is acquired' do
      allow(Legion::Cluster::Lock).to receive(:acquire).and_return(true)
      allow(Legion::Cluster::Lock).to receive(:release)
      leader.send(:attempt_election)
      expect(leader.leader?).to be true
    end

    it 'is not leader when lock is unavailable' do
      allow(Legion::Cluster::Lock).to receive(:acquire).and_return(false)
      leader.send(:attempt_election)
      expect(leader.leader?).to be false
    end

    it 'sets is_leader to false when attempt_election raises' do
      allow(Legion::Cluster::Lock).to receive(:acquire).and_raise(StandardError, 'db down')
      leader.send(:attempt_election)
      expect(leader.leader?).to be false
    end
  end
end

require 'legion/service'

RSpec.describe 'Cluster::Leader boot integration' do
  let(:service) { Legion::Service.allocate }

  before do
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:warn)
    allow(Legion::Logging).to receive(:emit_tagged)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:logging).and_return(nil)
  end

  context 'when cluster.leader_election is true' do
    before do
      allow(Legion::Settings).to receive(:[]).with(:cluster).and_return({ leader_election: true })
    end

    it 'starts leader election' do
      leader = instance_double(Legion::Cluster::Leader)
      allow(Legion::Cluster::Leader).to receive(:new).and_return(leader)
      allow(leader).to receive(:start)

      service.send(:setup_cluster)

      expect(leader).to have_received(:start)
    end
  end

  context 'when cluster.leader_election is false' do
    before do
      allow(Legion::Settings).to receive(:[]).with(:cluster).and_return({ leader_election: false })
    end

    it 'does not start leader election' do
      expect(Legion::Cluster::Leader).not_to receive(:new)
      service.send(:setup_cluster)
    end
  end

  context 'when cluster settings are nil' do
    before do
      allow(Legion::Settings).to receive(:[]).with(:cluster).and_return(nil)
    end

    it 'does not start leader election' do
      expect(Legion::Cluster::Leader).not_to receive(:new)
      service.send(:setup_cluster)
    end
  end
end
