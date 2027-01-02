# frozen_string_literal: true

require 'spec_helper'
require 'legion/cli/chat/tools/provider_health'

RSpec.describe Legion::CLI::Chat::Tools::ProviderHealth do
  subject(:tool) { described_class }

  let(:instances) { [] }
  let(:lanes) { [] }
  let(:snapshot) do
    Legion::Extensions::Llm::Inventory::Snapshot.new(
      generation:                1,
      instances_by_key:          instances.to_h { |instance| [instance.instance_key, instance] },
      lanes_by_id:               lanes.to_h { |lane| [lane.lane_id, lane] },
      publication_status_by_key: {}
    )
  end

  before do
    allow(Legion::Extensions::Llm::Inventory::Registry).to receive(:snapshot).and_return(snapshot)
  end

  def inventory_instance(provider_family:, instance_id:, availability:)
    key = instance_double(Legion::Extensions::Llm::Inventory::Identity::InstanceKey, provider_family: provider_family, instance_id: instance_id)
    fact = instance_double(Legion::Extensions::Llm::Inventory::AvailabilityFact, state: availability)
    instance_double(
      Legion::Extensions::Llm::Inventory::InstanceRecord,
      instance_key: key, availability: fact, publisher_id: 'local', publisher_token_id: 'publisher-token',
      published_sequence: 1, published_at: Time.utc(2026, 1, 1)
    )
  end

  def inventory_lane(provider_family:, instance_id:, model:)
    lane_id = Legion::Extensions::Llm::Inventory::Identity.compose_lane_id(
      tier: :cloud, provider_family: provider_family, instance_id: instance_id, type: :inference, model: model
    )
    instance_double(
      Legion::Extensions::Llm::Inventory::LaneRecord,
      lane_id: lane_id, provider_family: provider_family, instance_id: instance_id, model: model
    )
  end

  describe '.call' do
    context 'with published provider instances' do
      let(:instances) do
        [
          inventory_instance(provider_family: :anthropic, instance_id: 'east', availability: :available),
          inventory_instance(provider_family: :anthropic, instance_id: 'west', availability: :unavailable),
          inventory_instance(provider_family: :openai, instance_id: 'primary', availability: :unavailable)
        ]
      end
      let(:lanes) do
        [
          inventory_lane(provider_family: :anthropic, instance_id: 'east', model: 'claude-sonnet-4-6'),
          inventory_lane(provider_family: :anthropic, instance_id: 'west', model: 'claude-sonnet-4-6'),
          inventory_lane(provider_family: :openai, instance_id: 'primary', model: 'gpt-4.1')
        ]
      end

      it 'reports partial and complete unavailability without duplicating models across instances' do
        result = tool.call

        expect(result).to include('anthropic: 1/2 instances available, models=1', 'openai: 0/1 instances available, models=1')
        expect(result).to include('east: available', 'west: unavailable', 'primary: unavailable')
      end

      it 'filters a provider and displays its model names' do
        result = tool.call(provider: ' anthropic ')

        expect(result).to include('Provider: anthropic', '1/2 instances available', 'Models: claude-sonnet-4-6')
        expect(result).not_to include('openai', 'gpt-4.1')
      end

      it 'reports an unpublished provider as missing' do
        expect(tool.call(provider: 'bedrock')).to eq('Provider not found: bedrock')
      end

      it 'keeps instance availability and models in the same catalog generation during publication' do
        next_snapshot = Legion::Extensions::Llm::Inventory::Snapshot.new(
          generation: 2, instances_by_key: {}, lanes_by_id: {}, publication_status_by_key: {}
        )
        allow(Legion::Extensions::Llm::Inventory::Registry).to receive(:snapshot).and_return(snapshot, next_snapshot)

        expect(tool.call).to include('anthropic: 1/2 instances available, models=1', 'openai: 0/1 instances available, models=1')
      end
    end

    it 'reports an empty published inventory' do
      expect(tool.call).to eq('No providers published.')
    end
  end
end
