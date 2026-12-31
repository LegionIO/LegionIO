# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions'
require 'legion/ingress'
require 'legion/transport/in_process'

RSpec.describe Legion::Extensions, 'local subscription targets' do
  let(:entries) { [] }
  let!(:owner) { stub_const('Legion::Extensions::Orchard', Module.new { extend Legion::Extensions::Core }) }
  let(:runner) do
    stub_const('Legion::Extensions::Orchard::Runners::Harvest', Module.new do
      def self.report(count:, **) = { success: true, count: count }
      def self.inspect_stock(label:, **) = { success: true, label: label }
    end)
  end

  around do |example|
    old_tasks = described_class.local_tasks
    old_instances = described_class.instance_variable_get(:@running_instances)
    described_class.instance_variable_set(:@local_tasks, entries)
    described_class.instance_variable_set(:@running_instances, [])
    Legion::Settings.with_overlay(extensions: { orchard: { remote_invocable: false } }) { example.run }
  ensure
    described_class.instance_variable_set(:@local_tasks, old_tasks)
    described_class.instance_variable_set(:@running_instances, old_instances)
    Legion::Ingress.reset_runner_cache!
  end

  def local_actor(name:, &)
    actor = Class.new(Legion::Extensions::Actors::Subscription, &)
    actor.define_method(:queue) { raise 'local registration opened a queue' }
    stub_const("Legion::Extensions::Orchard::Actor::#{name}", actor)
    { extension: owner, extension_name: 'orchard', settings_path: [:orchard], actor_name: name.downcase, actor_class: actor }
  end

  it 'remains callable before the host installs extension discovery' do
    stub_const('Legion::Extensions', Module.new)
    expect(Legion::Ingress.local_runner?('Orchard')).to be(false)
  end

  it 'uses an explicit runner and selector without creating an AMQP consumer or an extra task' do
    target = runner
    entries << local_actor(name: 'Notify') do
      define_method(:runner_class) { target }
      def runner_function = 'report'
    end

    expect(Legion::Ingress.local_runner?(target.name)).to be(false)
    described_class.send(:dispatch_local_actors, entries)
    expect(entries.first).to include(runner_module: target, runner_function: 'report')
    expect(Legion::Ingress.local_runner?(target.name)).to be(true)
    expect(Legion::Runner::Status).not_to receive(:generate_task_id)
    expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)
    result = Legion::Ingress.run(payload: { count: 4 }, runner_class: target.name, function: 'report', source: :local)
    expect(result).to include(status: 'task.completed', task_id: nil, result: { success: true, count: 4 })
  end

  it 'resolves string references and honors the actor enable predicate' do
    target = runner
    entries << local_actor(name: 'Receive') do
      define_method(:runner_class) { target.name }
      def function = :report
    end
    entries << local_actor(name: 'Paused') do
      def runner_class = raise('a disabled actor was resolved')
      def enabled? = false
    end
    described_class.send(:dispatch_local_actors, entries)
    expect(entries.first).to include(runner_module: target, runner_function: :report)
    expect(entries.last).not_to have_key(:running_class)
  end

  it 'leaves the ordinary task arguments of a sibling function intact' do
    target = runner
    entries << local_actor(name: 'Notify') do
      define_method(:runner_class) { target }
      def runner_function = :report
    end

    described_class.send(:dispatch_local_actors, entries)
    expect(Legion::Ingress.local_runner?(target, function: 'report')).to be(true)
    expect(Legion::Ingress.local_runner?(target.name, function: :inspect_stock)).to be(false)
    result = Legion::Ingress.run(payload: { args: { label: 'fresh' } }, runner_class: target.name,
                                 function: 'inspect_stock', source: :local, generate_task: false, check_subtask: false)
    expect(result).to include(status: 'task.completed', result: { success: true, label: 'fresh' })
  end

  it 'preserves all functions for a pre-resolved same-name local runner' do
    target = runner
    actor = local_actor(name: 'Harvest') do
      define_method(:runner_class) { target }
      def runner_function = 'report'
    end
    entries << actor.merge(runner_class: target)

    described_class.send(:dispatch_local_actors, entries)
    expect(Legion::Ingress.local_runner?(target, function: :inspect_stock)).to be(true)
  end

  it 'keeps legacy actor actions and instance absorbers out of the direct module registry' do
    absorber = stub_const('Legion::Extensions::Orchard::Absorbers::Fruit', Class.new(Legion::Extensions::Absorbers::Base))
    entries << local_actor(name: 'Review') do
      def runner_class = self.class
      def runner_function = 'action'
      def action(payload) = payload
    end
    entries << local_actor(name: 'Collect') do
      define_method(:runner_class) { absorber.name }
      def runner_function = 'absorb'
    end
    described_class.send(:dispatch_local_actors, entries)
    expect(entries.first).to include(runner_class: entries.first[:actor_class], runner_function: 'action')
    expect(entries.last).to include(runner_class: absorber, runner_function: 'absorb')
    expect(entries).to all(satisfy { |entry| !entry.key?(:runner_module) })
  end

  it 'preserves the queue and checks the owner before every direct delivery' do
    session = Legion::Transport::InProcess::Session.new.start
    channel = session.create_channel
    exchange = channel.exchange("harvest-#{SecureRandom.uuid}")
    queue = Legion::Transport::InProcess::Queue.new(channel, "reports-#{SecureRandom.uuid}")
    queue.bind(exchange, routing_key: 'orchard.report')
    target = runner
    allow(described_class).to receive(:extension_handle_registry).and_return(Legion::Extensions::HandleRegistry.new)
    described_class.register_extension_handle('lex-orchard', state: :running)
    receiver = double(new: queue)
    subscriber = Class.new(Legion::Extensions::Actors::Subscription) do
      use_runner false
      define_method(:queue) { receiver }
      define_method(:runner_class) { target }
      def runner_function = 'report'
    end
    stub_const('Legion::Extensions::Orchard::Actor::Listen', subscriber)
    actor = subscriber.new
    expect(actor.instance_variable_get(:@queue)).to equal(queue)
    expect(actor.lex_name).to eq('orchard')
    allow(target).to receive(:report).and_call_original
    acknowledged = []
    allow(queue).to receive(:acknowledge).and_wrap_original do |method, tag|
      acknowledged << tag
      method.call(tag)
    end
    expect(Legion::Runner).not_to receive(:run)
    expect(Legion::Runner::Status).not_to receive(:update)
    expect(Legion::Transport::Messages::TaskUpdate).not_to receive(:new)
    expect(Legion::Transport::Messages::CheckSubtask).not_to receive(:new)

    Legion::Settings.with_overlay(client: { shutting_down: false }) do
      actor.subscribe
      exchange.publish(Legion::JSON.dump({ task_id: 555, count: 4 }), routing_key: 'orchard.report', content_type: 'application/json')
      expect(target).to have_received(:report).with(hash_including(task_id: 555, count: 4)).once
      expect(acknowledged.size).to eq(1)

      described_class.transition_extension_handle('lex-orchard', :stopping)
      exchange.publish(Legion::JSON.dump({ task_id: 556, count: 5 }), routing_key: 'orchard.report', content_type: 'application/json')
      expect(target).to have_received(:report).once
      expect(acknowledged.size).to eq(2)
      expect(acknowledged.uniq.size).to eq(2)
    end
  ensure
    actor&.cancel
    session&.close
  end
end
