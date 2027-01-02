# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/transport'
require 'legion/transport/messages/lex_register'

RSpec.describe Legion::Extensions, 'runner registration' do
  let(:deliveries) { [] }
  let(:outcomes) { [] }
  let(:queued) { Concurrent::Array.new }

  around do |example|
    keys = %i[@pending_registrations @extensions @extension_handle_registry @registration_flush_started @registration_draining]
    previous = keys.to_h { |key| [key, described_class.instance_variable_get(key)] }
    described_class.instance_variable_set(:@pending_registrations, queued)
    described_class.instance_variable_set(:@registration_flush_started, false)
    described_class.instance_variable_set(:@registration_draining, Concurrent::AtomicBoolean.new(false))
    described_class.instance_variable_set(:@extension_handle_registry, Legion::Extensions::HandleRegistry.new)
    transport = Legion::Transport::Settings.default.merge(messages: { encrypt: false })
    Legion::Settings.with_overlay(transport: transport) { example.run }
  ensure
    previous.each { |key, value| described_class.instance_variable_set(key, value) }
  end

  before do
    allow(Legion::Transport::Messages::LexRegister).to receive(:new).and_wrap_original do |constructor, **fields|
      message = constructor.call(**fields)
      allow(message).to receive(:publish) do |options|
        expect(options).to include(publisher_confirm: true, return_result: true, mandatory: true, spool: false)
        deliveries << Legion::JSON.load(message.encode_message)
        outcome = outcomes.empty? ? { status: :accepted, accepted: true } : outcomes.shift
        raise outcome if outcome.is_a?(Exception)

        outcome
      end
      message
    end
  end

  def component(name:, remote: true, type: 'meta', actor_class: Legion::Extensions::Actors::Subscription)
    owner = stub_const("Legion::Extensions::#{name}", Module.new { extend Legion::Extensions::Core })
    transport = stub_const("#{owner.name}::Transport", Module.new { extend Legion::Extensions::Transport })
    %i[require_transport_items auto_create_dlx_exchange auto_create_dlx_queue].each { |hook| allow(transport).to receive(hook) }
    transport.build
    allow(transport).to receive(:default_exchange_name).and_return(owner.amqp_prefix)
    runner = stub_const("#{owner.name}::Runners::Report", Module.new { extend Legion::Extensions::Definitions })
    runner.definition(:archive, remote_invocable: false)
    allow(owner).to receive(:remote_invocable?).and_return(remote)
    actor = { extension: owner, extension_name: owner.extension_name, settings_path: owner.settings_path, actor_name: :report,
              actor_class: actor_class, runner_class: runner, type: type }
    info = { extension_name: owner.extension_name, settings_path: owner.settings_path, runner_name: 'report', runner_class: runner.name,
             runner_module: runner, runner_path: '/private/report.rb', class_methods: { list: { args: [%i[keyreq id]] }, archive: { args: [] } } }
    allow(owner).to receive(:actors).and_return(report: actor)
    allow(owner).to receive(:runners).and_return(report: info)
    owner
  end

  def bind_route(transport:, queue:, exchange:, key:, confirmed: true)
    namespace = transport::Queues
    target = if namespace.const_defined?(queue, false)
               namespace.const_get(queue, false)
             else
               stub_const("#{namespace.name}::#{queue}", Class.new(Legion::Transport::Queue))
             end
    receiver = target.allocate
    allow(target).to receive(:new).and_return(receiver)
    allow(receiver).to receive(:bind).and_return(confirmed && receiver)
    source = Class.new(Legion::Transport::Exchange)
    sender = source.allocate
    allow(source).to receive(:new).and_return(sender)
    allow(sender).to receive(:name).and_return("t.example.#{exchange}")
    allow(sender).to receive(:exchange_name).and_return(exchange)
    transport.bind(source, target, routing_key: key)
  end

  it 'batches nonempty components separately and carries local-only policy through the wire' do
    root = component(name: 'Garden')
    child = component(name: 'Garden::Seed', remote: false)
    empty = Module.new { def self.runners = {} }
    described_class.send(:queue_registrations, components: [root, empty, child])
    expect(deliveries).to be_empty

    2.times { described_class.flush_pending_registrations! }
    expect(deliveries.size).to eq(1)
    expect(deliveries.first[:function]).to eq('save')
    groups = deliveries.first.fetch(:opts)
    expect(groups.size).to eq(2)
    first, second = groups.map { |group| group.fetch(:report) }
    expect(first).to include(extension_class: root.name, remote_invocable: true, routing_key: 'lex.garden.runners.report')
    expect(first[:class_methods][:list]).to include(remote_invocable: true, args: [%w[keyreq id]])
    expect(first[:class_methods][:archive][:remote_invocable]).to be(false)
    expect(first.keys).not_to include(:runner_module, :runner_path)
    expect(second).to include(extension_class: child.name, remote_invocable: false, settings_path: %w[garden seed], routing_key: nil)
    expect(second[:class_methods].values).to all(include(remote_invocable: false))
    expect(root.runners[:report][:class_methods][:list]).not_to have_key(:remote_invocable)
  end

  it 'leaves timer runners local and avoids inventing a generic route for a custom subscription' do
    timer = component(name: 'Timer', type: 'literal', actor_class: Legion::Extensions::Actors::Once)
    custom = component(name: 'Custom', type: 'literal')
    expect(described_class.registration_runners(component: timer)[:report]).to include(remote_invocable: false, routing_key: nil)
    expect(described_class.registration_runners(component: custom)[:report]).to include(remote_invocable: false, routing_key: nil)
  end

  it 'matches a literal subscription only on its own queue and unscoped exchange without rebuilding topology' do
    owner = component(name: 'Garden', type: 'literal')
    transport = owner.transport_class
    allow(transport).to receive(:default_exchange_name).and_return('shared')
    expect(transport).not_to receive(:e_to_q)
    expect(transport).not_to receive(:additional_e_to_q)
    bind_route(transport: transport, queue: 'Report', exchange: 'other', key: 'lex.garden.runners.report.#')
    bind_route(transport: transport, queue: 'Report', exchange: 'shared', key: 'lex.garden.runners.other.#')
    expect(described_class.registration_runners(component: owner)[:report]).to include(remote_invocable: false, routing_key: nil)

    bind_route(transport: transport, queue: 'Report', exchange: 'shared', key: 'lex.garden.runners.report.#')
    record = described_class.registration_runners(component: owner).fetch(:report)
    expect(record).to include(exchange: 'shared', routing_key: 'lex.garden.runners.report', remote_invocable: true)
    expect(record[:class_methods][:archive][:remote_invocable]).to be(false)
    allow(owner).to receive(:remote_invocable?).and_return(false)
    expect(described_class.registration_runners(component: owner)[:report]).to include(remote_invocable: false, routing_key: nil)
  end

  it 'uses the name exchange only when every eligible runner has exactly one matching catalogue queue' do
    owner = component(name: 'Garden')
    transport = owner.transport_class
    info = owner.runners.fetch(:report)
    actor = owner.actors.fetch(:report)
    allow(owner).to receive(:runners).and_return(report: info, audit: info.merge(runner_name: 'audit'))
    allow(owner).to receive(:actors).and_return(report: actor, audit: actor.merge(actor_name: :audit))
    bind_route(transport: transport, queue: 'Report', exchange: 'lex.garden', key: 'lex.garden.runners.report.#')
    bind_route(transport: transport, queue: 'Audit', exchange: 'lex.garden', key: 'lex.garden.runners.audit.#')
    bind_route(transport: transport, queue: 'Report', exchange: 'garden', key: 'garden.report.*')
    bind_route(transport: transport, queue: 'Audit', exchange: 'garden', key: 'garden.audit.#', confirmed: false)
    expect(described_class.registration_runners(component: owner)[:report][:routing_key]).to eq('lex.garden.runners.report')

    bind_route(transport: transport, queue: 'Audit', exchange: 'garden', key: 'garden.audit.#')
    records = described_class.registration_runners(component: owner)
    expect(records[:report]).to include(exchange: 'garden', routing_key: 'garden.report')
    expect(records[:audit]).to include(exchange: 'garden', routing_key: 'garden.audit')
    expect(records[:audit][:class_methods][:archive][:remote_invocable]).to be(false)

    bind_route(transport: transport, queue: 'Report', exchange: 'garden', key: 'garden.audit.#')
    expect(described_class.registration_runners(component: owner)[:report][:routing_key]).to eq('lex.garden.runners.report')
  end

  it 'honors per-runner settings when the component permits remote invocation' do
    owner = component(name: 'Garden')
    Legion::Settings.with_overlay(extensions: { garden: { runners: { report: { remote_invocable: false } } } }) do
      expect(described_class.registration_runners(component: owner)[:report]).to include(remote_invocable: false, routing_key: nil)
    end
  end

  it 'publishes direct loads after an empty boot flush and accepts legacy nil publication results' do
    described_class.flush_pending_registrations!
    outcomes << nil
    described_class.send(:queue_registrations, components: [component(name: 'Garden')])
    described_class.flush_pending_registrations!
    expect(deliveries.size).to eq(1)
    expect(deliveries.first[:opts]).to have_key(:report)
  end

  context 'with a connected database' do
    let(:owner) { component(name: 'Lex') }
    let(:runner) { owner.runners.fetch(:register).fetch(:runner_module) }

    around { |example| Legion::Settings.with_overlay(data: { connected: true }) { example.run } }

    before do
      actor = owner.actors.fetch(:report).merge(actor_name: :register)
      info = owner.runners.fetch(:report).merge(runner_name: 'register')
      allow(owner).to receive(:actors).and_return(register: actor)
      allow(owner).to receive(:runners).and_return(register: info)
      described_class.instance_variable_set(:@extensions, [{ gem_name: 'lex-lex', tool_components: [owner] }])
      described_class.register_extension_handle('lex-lex', state: :running)
      queued.push({ first: {} }, { second: {} })
      spec = Gem::Specification.new do |item|
        item.name = 'lex-lex'
        item.version = '0.3.6'
      end
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge('lex-lex' => spec))
    end

    it 'runs one local save per pending registration without a transport copy or subtask' do
      expect(Legion::Runner).to receive(:run).ordered.with(
        runner_class: runner, function: 'save', args: { opts: { first: {} } }, check_subtask: false, generate_task: false
      ).and_return(success: true, result: { success: true })
      expect(Legion::Runner).to receive(:run).ordered.with(
        runner_class: runner, function: 'save', args: { opts: { second: {} } }, check_subtask: false, generate_task: false
      ).and_return(success: true, result: { success: true })
      2.times { expect(described_class.flush_pending_registrations!(transport: false)).to be(true) }
      expect(queued).to be_empty
      expect(deliveries).to be_empty
    end

    it 'uses transport when the local extension is not dispatchable' do
      described_class.update_extension_handle('lex-lex', state: :stopped)
      expect(Legion::Runner).not_to receive(:run)
      expect(described_class.flush_pending_registrations!).to be(true)
      expect(deliveries.size).to eq(1)
    end

    it 'does not bypass a disabled local handler or publish with transport disabled' do
      expect(Legion::Runner).not_to receive(:run)
      Legion::Settings.with_overlay(extensions: { lex: { runners: { register: { enabled: false } } } }) do
        expect(described_class.flush_pending_registrations!(transport: false)).to be(false)
      end
      expect(queued.size).to eq(2)
      expect(deliveries).to be_empty
    end

    it 'uses transport if the local extension has no registration runner' do
      allow(owner).to receive(:runners).and_return({})
      expect(Legion::Runner).not_to receive(:run)
      expect(described_class.flush_pending_registrations!).to be(true)
      expect(deliveries.size).to eq(1)
    end

    it 'retains the batch when local persistence fails and does not submit a second copy' do
      allow(Legion::Runner).to receive(:run).and_return(success: false, result: { success: false })
      expect { described_class.flush_pending_registrations! }.to raise_error(RuntimeError, 'Local extension registration failed')
      expect(queued.size).to eq(2)
      expect(deliveries).to be_empty
    end

    context 'with the activated native batch API' do
      before { Gem.loaded_specs.fetch('lex-lex').version = '0.3.7' }

      it 'saves the exact queued groups together and preserves later appends' do
        calls = []
        allow(Legion::Runner).to receive(:run) do |**args|
          calls << args
          queued << { third: {} } if calls.size == 1
          { success: true, result: { success: true } }
        end

        expect(described_class.flush_pending_registrations!(transport: false)).to be(true)
        expect(calls.map { |args| args.fetch(:args).fetch(:opts) }).to eq([[{ first: {} }, { second: {} }], [{ third: {} }]])
        expect(calls).to all(include(runner_class: runner, function: 'save', check_subtask: false, generate_task: false))
        expect(queued).to be_empty
        expect(deliveries).to be_empty
      end

      it 'retains every group on an inner refusal without a scalar retry' do
        expect(Legion::Runner).to receive(:run).once.with(
          runner_class: runner, function: 'save', args: { opts: [{ first: {} }, { second: {} }] },
          check_subtask: false, generate_task: false
        ).and_return(success: true, result: { success: false })

        expect { described_class.flush_pending_registrations! }.to raise_error(RuntimeError, 'Local extension registration failed')
        expect(queued.to_a).to eq([{ first: {} }, { second: {} }])
        expect(deliveries).to be_empty
      end

      it 'retains the exact batch if persistence or cache refresh raises' do
        expect(Legion::Runner).to receive(:run).once.and_raise(IOError, 'cache refresh failed')

        expect { described_class.flush_pending_registrations! }.to raise_error(IOError, 'cache refresh failed')
        expect(queued.to_a).to eq([{ first: {} }, { second: {} }])
        expect(deliveries).to be_empty
      end

      it 'retains the same queue and drains a producer append at the final empty observation' do
        late = component(name: 'LateRegistration')
        closing = Queue.new
        resume = Queue.new
        start = Queue.new
        announced = false
        worker = nil
        calls = []
        allow(Legion::Runner).to receive(:run) do |**args|
          calls << args
          { success: true, result: { success: true } }
        end
        allow(queued).to receive(:empty?).and_wrap_original do |original|
          empty = original.call
          if empty && Thread.current == worker && !announced
            announced = true
            closing << true
            resume.pop
          end
          empty
        end
        worker = Thread.new do
          start.pop
          Legion::Settings.with_overlay(data: { connected: true }) do
            described_class.flush_pending_registrations!(transport: false)
          end
        end
        start << true
        Timeout.timeout(2) { closing.pop }
        described_class.send(:queue_registrations, components: [late])
        resume << true
        expect(worker.join(2)).to equal(worker)
        expect(worker.value).to be(true)
        expect(calls.size).to eq(2)
        expect(calls.last.dig(:args, :opts).first.dig(:report, :extension_name)).to eq('late_registration')
        expect(described_class.instance_variable_get(:@pending_registrations)).to equal(queued)
        expect(queued).to be_empty
      ensure
        resume << true
        worker&.join(2)
      end
    end
  end

  it 'uses the transport byte limit and retries only unconfirmed groups' do
    groups = %w[one two three].map { |name| { report: { extension_name: name } } }
    queued.concat(groups)
    limit = Legion::JSON.dump({ function: 'save', opts: [groups.last] }).bytesize
    allow(Legion::Transport::Messages::LexRegister).to receive(:max_payload_bytes).and_return(limit)
    outcomes.push({ status: :accepted, accepted: true }, { status: :unroutable, accepted: false })

    expect(described_class.flush_pending_registrations!).to be(false)
    expect(queued).to eq(groups.drop(1))
    expect(described_class.flush_pending_registrations!).to be(true)
    expect(deliveries.map { |body| body[:opts] }).to eq([[groups[0]], [groups[1]], [groups[1]], [groups[2]]])
    expect(deliveries.map { |body| Legion::JSON.dump(body).bytesize }).to all(be <= limit)
  end

  it 'retains the queue and propagates unexpected publication errors' do
    queued << { report: { extension_name: 'garden' } }
    outcomes << ArgumentError.new('invalid envelope')
    expect { described_class.flush_pending_registrations! }.to raise_error(ArgumentError, 'invalid envelope')
    expect(queued.size).to eq(1)
    described_class.flush_pending_registrations!
    expect(deliveries.last).to eq(deliveries.first)
  end

  it 'splits an oversized component by runner and then by complete signatures' do
    signature = { args: [%w[keyreq id]], remote_invocable: false }
    methods = { list: signature, show: signature }
    info = { extension_name: 'garden', class_methods: methods }
    queued << { first: info, other: info }
    fragment = { first: info.merge(class_methods: { list: signature }) }
    limit = Legion::JSON.dump({ function: 'save', opts: [fragment] }).bytesize
    allow(Legion::Transport::Messages::LexRegister).to receive(:max_payload_bytes).and_return(limit)
    expect(described_class.flush_pending_registrations!).to be(true)
    expect(deliveries.map { |body| Legion::JSON.dump(body).bytesize }).to all(be <= limit)
    pairs = deliveries.flat_map { |body| body[:opts] }.map do |group|
      name, record = group.first
      expect(record[:class_methods].values).to eq([signature])
      [name, record[:class_methods].keys.first]
    end
    expect(pairs).to contain_exactly(%i[first list], %i[first show], %i[other list], %i[other show])
  end

  it 'retains one indivisible signature for retry after the configured limit is corrected' do
    queued << { report: { class_methods: { list: { args: [%w[keyreq id]] } } } }
    allow(Legion::Transport::Messages::LexRegister).to receive(:max_payload_bytes).and_return(1)
    expect { described_class.flush_pending_registrations! }.to raise_error(Legion::Transport::PayloadTooLarge)
    expect(deliveries).to be_empty
    expect(queued.size).to eq(1)
    allow(Legion::Transport::Messages::LexRegister).to receive(:max_payload_bytes).and_call_original
    expect(described_class.flush_pending_registrations!).to be(true)
    expect(deliveries.size).to eq(1)
  end
end
