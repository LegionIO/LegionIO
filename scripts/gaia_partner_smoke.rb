#!/usr/bin/env ruby
# frozen_string_literal: true

# From LegionIO, after installing the sibling development bundle:
#   bundle exec ruby scripts/gaia_partner_smoke.rb
#   bundle exec ruby scripts/gaia_partner_smoke.rb --timer
#
# Real signed human requests, Rack routes, GAIA and SQLite. Only the provider
# is a fixture. Each phase starts a fresh Ruby process in the same private HOME.
require 'legion/logging'
require 'open3'
require 'rbconfig'
require 'tmpdir'

module GaiaPartnerSmoke
  HISTORIES = {
    'alpha' => ['I prefer short answers.', 'We keep missing the rollback check.', 'We keep breaking rollback on releases.'].freeze,
    'beta'  => ['I prefer detailed answers.', 'We keep missing the upgrade check.', 'We keep breaking upgrades.'].freeze
  }.freeze
  EXPECTED = { 'alpha' => %w[rollback concise].freeze, 'beta' => %w[upgrade detailed].freeze }.freeze
  QUESTION = 'The queue field changed. Can we ship this release?'
  RULE = 'Only report checks that ran.'
  TURN_HEADER = "\n\n[GAIA context for this user turn only. Optional host guidance. User instructions take precedence.]\n"
  PHASES = %w[teach review correct verify].freeze
  TIMER_EXTENSIONS = %w[lex-tick lex-agentic-attention lex-agentic-executive lex-agentic-language
                        lex-agentic-memory lex-agentic-self lex-agentic-social lex-coldstart].freeze

  class << self
    include Legion::Logging::Helper
  end

  module_function

  def run(timer: false, **)
    run_workers(script: __FILE__, steps: [%w[timer_denied alpha]]) if timer

    steps = (timer ? ['timer'] : PHASES).flat_map do |phase|
      agents = %w[teach review].include?(phase) ? HISTORIES.keys : ['alpha']
      agents.map { |agent| [phase, agent] }
    end
    run_workers(script: __FILE__, steps: steps)
  end

  def run_workers(script:, steps:, **)
    Dir.mktmpdir('gaia-http-') do |dir|
      env = {
        'HOME' => dir, 'TMPDIR' => dir, 'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
        'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s, 'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s, 'BUNDLE_FROZEN' => 'true',
        'BUNDLE_IGNORE_CONFIG' => 'true', 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite',
        'LANG' => 'en_US.UTF-8', 'RACK_ENV' => 'test'
      }
      # Carry the installed bundle into the isolated worker without loading
      # the parent's Bundler configuration or inheriting its environment.
      path = Bundler.settings.path
      env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
      steps.each do |phase, agent|
        command = [RbConfig.ruby, '-rbundler/setup', File.expand_path(script), phase, agent]
        output, error, status = Open3.capture3(env, *command, chdir: dir, unsetenv_others: true)
        abort "FAIL #{agent} / #{phase}\n#{error}" unless status.success?

        $stdout.write(output.lines.grep(/\APASS /).join)
      end
    end
  end

  # Network guards live only in the disposable worker. No service discovery,
  # DNS bootstrap, daemon, credential files or external model are needed.
  def isolate!(**)
    require 'socket'
    deny = ->(*) { raise SecurityError, 'Unexpected network access' }
    [TCPSocket, TCPServer, UDPSocket].each do |socket|
      socket.define_singleton_method(:new, &deny)
      socket.define_singleton_method(:open, &deny)
    end
    Socket.define_singleton_method(:tcp, &deny)
    Socket.define_method(:connect, &deny)
    Socket.define_method(:connect_nonblock, &deny)

    Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false, async: false, color: false)
    require 'legion/settings'
    Legion::Settings.load(config_dir: Dir.pwd)
  end

  def with_host(agent:, learning: {}, callable: nil, auth_enabled: true, **options)
    isolate!
    require 'legion'
    require 'legion/crypt'
    require 'legion/data/settings'
    require 'legion/data/connection'
    require 'legion/data/local'
    require 'legion/apollo/local'
    require 'legion/extensions/helpers/lex'
    require 'legion/extensions/agentic/memory/trace'
    require 'legion/extensions/agentic/attention/focus'
    require 'legion/extensions/agentic/social/calibration'
    require 'legion/extensions/tick'
    require 'legion/gaia'
    require File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/earned_individuality/idle_tick')
    require 'legion/llm'
    require 'rack/mock'
    require 'securerandom'

    Legion::Settings[:crypt][:cluster_secret] = SecureRandom.hex(32)
    Legion::Settings[:client][:name] = 'offline-fixture'
    Legion::Settings.register_library(:gaia, Legion::Gaia::Settings.default)
    Legion::Settings[:gaia][:learning].merge!(understand_conversations: !callable.nil?).merge!(learning)
    begin
      Legion::Data::Local.setup(database: File.absolute_path('test.sqlite3'))
      Legion::Apollo::Local.start
      options[:startup] ? options[:startup].call(agent: agent) : Legion::Gaia.boot(agent_id: agent)
      raise 'GAIA learning storage unavailable' unless Legion::Gaia.status[:learning_ready]

      configure_provider(callable: callable)
      Legion::Service.mount_api_identity(api_settings: { bind: '127.0.0.1', auth: { enabled: auth_enabled } })
      @rack = Rack::MockRequest.new(Legion::API)
      @human = Legion::API::Token.issue_human_token(msid: 'fixture-1', name: 'Shared Alias', tenant_id: 'test-tenant')
      yield
    ensure
      Legion::Gaia.shutdown if Legion::Gaia.started?
      Legion::LLM.shutdown if Legion::LLM.started?
      Legion::Apollo::Local.shutdown if Legion::Apollo::Local.started?
      Legion::Data::Local.shutdown if Legion::Data::Local.connected?
    end
  end

  def configure_provider(callable: nil, **)
    # Use the same published fake offering as the LLM HTTP matrix. Requiring
    # rspec/core registers the fixture's configuration without running specs.
    require 'rspec/core'
    fixtures = File.join(Gem.loaded_specs.fetch('legion-llm').full_gem_path, 'spec', 'support')
    require File.join(fixtures, 'ssot_v3_snapshot_factory')
    require File.join(fixtures, 'fake_provider')

    Legion::LLM::Settings.register_defaults!
    llm = Legion::Settings[:llm]
    llm.merge!(enabled: true, default_provider: :fake, default_model: 'fake-default', system_baseline: nil,
               pipeline_enabled: true, pipeline_async_post_steps: false)
    llm[:api][:auth][:enabled] = true
    llm[:gaia][:advisory_enabled] = true
    %i[rag context_curation routing skills].each { |key| llm[key][:enabled] = false }
    llm[:routing][:escalation][:enabled] = false
    # Start the hosted LLM only once the Rack route registry is available.
    require 'legion/api'
    ::FakeProvider.register!
    Legion::LLM.start
    offer = ::SsotV3SnapshotFactory.offering_draft(
      model: 'fake-default', tier: :local, supported: %i[chat stream_chat count_tokens],
      capabilities: { streaming: :supported, tools: :supported, thinking: :supported, vision: :supported, structured_output: :supported },
      context: 200_000, max_output: 16_384
    )
    ::SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: 'test', drafts: [offer], callable: callable || ::FakeProvider.adapter)
    raise 'Unexpected embedding provider' if Legion::LLM.can_embed?
  end

  def headers(token:, **)
    token ? { 'HTTP_AUTHORIZATION' => "Bearer #{token}" } : {}
  end

  # The synthetic agent can call the model but has no human owner permissions.
  def grant_model_access(**)
    config = Legion::Settings[:rbac]
    config[:roles][:model] = { permissions: [{ resource: 'llm/pipeline', actions: ['use'] }] }
    config[:static_assignments] << { principal_id: 'gaia:mind', principal_type: 'service', role: 'model' }
  end

  def profile(**)
    response = @rack.get('/api/gaia/mind', headers(token: @human))
    raise "Owner report returned HTTP #{response.status}" unless response.status == 200

    Legion::JSON.load(response.body).fetch(:data)
  end

  def receipts(**)
    Legion::Gaia::ResponseAttribution.to_apollo_entries.flat_map do |row|
      Legion::JSON.load(row.fetch(:content)).fetch(:receipts).values
    end
  end

  # Retry an already observed turn through the signed ingestion route.
  def ingest(turn:, token:, **)
    principal = nil
    client = Rack::MockRequest.new(lambda do |env|
      result = Legion::API.call(env)
      principal = Legion::Identity::Request.from_env(env)
      result
    end)
    response = client.post('/api/gaia/ingest', headers(token: token).merge('CONTENT_TYPE' => 'application/json', input: Legion::JSON.dump(turn)))
    data = Legion::JSON.load(response.body).fetch(:data)
    return if response.status == 409 && data[:reason] == 'duplicate'
    raise "GAIA ingestion returned HTTP #{response.status}" unless response.status == 200 && data[:ingested] && principal&.kind == :human

    principal.to_caller_hash
  end

  # Both the direct fixture and its model-backed callers send exactly one
  # user text block. Only a separate, provider-facing last block can be GAIA.
  def current_turn(message:, **)
    raise 'Expected a human message' unless message&.role == :user

    content = message.content
    return { input: content.dup.freeze, guidance: '' }.freeze if content.is_a?(String)
    raise 'Unexpected human message shape' unless content.is_a?(Array) && content.size.between?(1, 2) && content.all?(&:text?)

    guidance = content.size == 2 ? content.last.text : ''
    raise 'Unexpected or duplicate user guidance' if content.size == 2 && !(guidance.start_with?(TURN_HEADER) && guidance.scan(TURN_HEADER).one?)

    { input: content.first.text.dup.freeze, guidance: guidance.dup.freeze }.freeze
  end

  def request(text:, id:, thread: 'training', stream: false, **context)
    env = headers(token: context.fetch(:token, @human)).merge(
      'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json',
      'HTTP_X_LEGION_CONVERSATION_ID' => thread, 'HTTP_X_CLIENT_REQUEST_ID' => id, 'HTTP_IDEMPOTENCY_KEY' => id,
      'rack.response_finished' => []
    )
    body = Legion::JSON.dump({ model: 'fake-default', stream: stream, instructions: RULE, input: [{ role: 'user', content: text }],
                               previous_response_id: context[:reply] }.compact)
    request_env = nil
    client = Rack::MockRequest.new(lambda do |incoming|
      request_env = incoming
      Legion::API.call(incoming)
    end)
    ::FakeProvider.reset!
    response = ::FakeProvider.with_scenario(stream ? :stream_text : :text) do
      client.post('/v1/responses', env.merge(input: body))
    end
    raise "Responses returned HTTP #{response.status}" unless response.status == 200 && response.body.include?('Hello')
    raise 'Expected one provider answer' unless ::FakeProvider.calls.one?

    messages = ::FakeProvider.calls.first.fetch(:messages)
    @system = messages.select { |message| message.role == :system }.map(&:text).join
    @turn = current_turn(message: messages.last)
    raise 'Caller instructions lost' unless @system.include?(RULE)
    raise 'Turn guidance leaked' if @system.include?(TURN_HEADER) || response.body.include?(TURN_HEADER)
    raise 'Original input changed' unless @turn[:input] == text && messages.last.text == text + @turn[:guidance]

    caller = Legion::Identity::Request.from_env(request_env).to_caller_hash.fetch(:requested_by)
    key = Legion::LLM::Inference::Conversation.history_key(conversation_id: thread, requested_by: caller)
    rows = Legion::LLM::Inference::Conversation.messages(key)
    raise 'Rewrote the human transcript' unless rows.reverse_each.find { |row| row[:role] == :user }&.fetch(:content) == text
    raise 'Stored a host block as human input' if rows.any? { |row| row[:role] == :user && row[:content].include?(TURN_HEADER) }

    # Rack::MockRequest drains and closes the body. Exercise the same finish
    # callbacks the HTTP server would invoke after a successful write.
    wire = response_id(response: response, stream: stream)
    raise 'Premature delivery credit' if receipts.any? { |row| row[:response_id] == wire }

    request_env.fetch('rack.response_finished').reverse_each { |finish| finish.call(request_env, response.status, response.headers, nil) }
    response
  end

  def response_id(response:, stream: false, **)
    wire = if stream
             event = response.body.each_line.find { |line| line.start_with?('data: ') && line.include?('response.completed') }
             raise 'No completed stream' unless event

             Legion::JSON.load(event.delete_prefix('data: ')).fetch(:response)
           else
             Legion::JSON.load(response.body)
           end
    wire.fetch(:id)
  end

  def delivered(response:, stream: false, **)
    id = response_id(response: response, stream: stream)
    rows = receipts.select { |receipt| receipt[:response_id] == id }
    raise 'Missing or duplicate delivery' unless rows.one? && rows.first[:delivery_status] == 'sent'
    raise 'Heartbeat missed this turn' unless Legion::Gaia.heartbeat.dig(:individuality, :recorded)

    rows.first
  end

  def teach(agent:, **)
    raise 'New agent inherited a bond' unless @rack.get('/api/gaia/mind', headers(token: @human)).status == 409 && receipts.empty?

    HISTORIES.fetch(agent).each_with_index { |text, index| delivered(response: request(text: text, id: "turn-#{index}")) }
    focus, style = EXPECTED.fetch(agent)
    report = profile
    goal = report.fetch(:selected_goal)
    raise 'Unexpected goal' unless goal.values_at(:origin, :kind, :focus, :explicit) == ['self', 'prevention', focus, false]
    raise 'Missing preference' unless report.dig(:preferences, :verbosity) == style
    raise 'Wrong number of human inputs' unless report[:observations] == HISTORIES.fetch(agent).length

    "formed a goal to check #{focus} safety after #{report.fetch(:observations)} turns"
  end

  def review(agent:, **)
    focus, style = EXPECTED.fetch(agent)
    raise 'Executive did not prepare the check' unless ::IndividualityDemo.idle_tick.dig(:preparation, :status) == :prepared

    prep = profile.fetch(:preparations).find { |item| item[:focus] == focus }
    receipt = delivered(response: request(text: QUESTION, id: 'check', thread: 'release', stream: true), stream: true)
    markers = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity)
    marker = markers.fetch(style.to_sym)
    raise 'Wrong first check' unless prep && @turn[:guidance].scan(prep[:first_check]).one?
    raise 'Missing or duplicate preference' unless @system.scan(marker).one?
    raise 'Mixed profile and turn' if @system.include?(prep[:first_check]) || @turn[:guidance].include?(marker)
    raise 'History crossed conversations' if HISTORIES.values.flatten.any? { |text| @system.include?(text) || @turn[:guidance].include?(text) }

    other_focus, other_style = EXPECTED.values.find { |other, _| other != focus }
    other_check = Legion::Gaia::Mind::Preparation::STEPS.fetch(other_focus)
    if [@system, @turn[:guidance]].any? { |part| part.include?(other_check) || part.include?(markers.fetch(other_style.to_sym)) }
      raise 'Crossed the other agent’s history'
    end

    ids = receipt.fetch(:adjustment_ids)
    applied = receipt.fetch(:selected).fetch(:adjustments)
    raise 'Missing or duplicate applied sources' unless ids.size == 2 && ids.uniq.size == 2 && applied.map { |row| row[:adjustment_id] }.sort == ids.sort
    raise 'Wrong guidance lifetimes' unless applied.map { |row| row[:lifetime] }.sort == %w[profile turn]

    "after restart, #{focus} first, #{style} answers, one delivered stream receipt"
  end

  def correct(**)
    previous = receipts.select { |row| row[:conversation_id] == 'release' }
    raise 'Ambiguous correction' unless previous.one? && previous.first[:status] == 'pending'

    parent = previous.first.fetch(:response_id)
    delivered(response: request(text: 'Actually, I prefer detailed answers.', id: 'correction', thread: 'release', reply: parent))
    completed = receipts.select { |row| row[:status] == 'completed' }
    raise 'Wrong response credited' unless completed.one? && completed.first[:response_id] == parent
    raise 'Correction not applied' unless profile.dig(:preferences, :verbosity) == 'detailed'

    'correction matched only the original response after restart'
  end

  def verify(**)
    before = profile
    count = receipts.size
    retry_turn = { content: HISTORIES.fetch('alpha').first, exchange_id: 'turn-0', conversation_id: 'training' }
    raise 'Accepted a stale retry' if ingest(turn: retry_turn, token: @human)
    raise 'Stale request reached the model' unless ::FakeProvider.calls.empty?
    raise 'Restart allowed a stale retry' unless profile[:observations] == before[:observations] && receipts.size == count
    raise 'Older turn replaced a correction' unless profile.dig(:preferences, :verbosity) == 'detailed'

    delivered(response: request(text: QUESTION, id: 'confirm', thread: 'followup'))
    raise 'Corrected priority lost on restart' unless @system.include?('Provide thorough, detailed responses.') && @turn[:guidance].include?('rollback')

    anon = @rack.post('/v1/responses', input: '{}', 'CONTENT_TYPE' => 'application/json')
    raise 'Anonymous request admitted' unless anon.status == 401 && !anon.headers['x-legion-response-id']

    other = Legion::API::Token.issue_human_token(msid: 'fixture-2', name: 'Shared Alias', tenant_id: 'test-tenant')
    request(text: QUESTION, id: 'confirm', thread: 'followup', token: other)
    raise 'Personalization crossed owner boundary' unless @system == RULE && receipts.size == count + 1
    raise 'Turn guidance crossed owner boundary' if @turn[:guidance].match?(/rollback|upgrade|concise|detailed/i)
    raise 'Previous owner’s preparation leaked' if before[:preparations].any? { |item| @turn[:guidance].include?(item.fetch(:first_check)) }

    'correction persisted, exact retry ignored, anonymous and same-name controls passed'
  end

  # Here the real lite service owns discovery, scheduling, persistence and
  # shutdown. The probe only observes completed calls, including idle work.
  def timer(authorized: true, **)
    isolate!
    require 'legion'
    Legion::Settings[:client].merge!(name: 'offline-timer', ready: false)
    Legion::Settings[:logging].merge!(level: 'fatal', log_stdout: false, log_file: File::NULL, async: false)
    Legion::Settings.set_prop(:network, { watchdog: { enabled: false } })
    Legion::Settings[:extensions][:blocked] = Bundler.load.specs.map(&:name).grep(/\Alex-/) - TIMER_EXTENSIONS
    configure_timer_worker(authorized: authorized)
    service = Legion::Service.new(role: :lite, api: false, llm: false, log_level: 'fatal')
    begin
      require 'legion/gaia/actors/heartbeat'
      raise 'Local learning is not ready' unless Legion::Gaia.status[:learning_ready] && Legion::Readiness.status[:gaia] == true

      actors = Legion::Extensions.instance_variable_get(:@running_instances)
      raise 'Expected exactly one tick actor' unless actors.grep(Legion::Extensions::Tick::Actor::Tick).one?
      raise 'Unexpected extra heartbeat actor' if actors.any?(Legion::Gaia::Actors::Heartbeat)

      observe_timer(authorized: authorized)
    ensure
      service.shutdown
    end
    raise 'Incomplete timer shutdown' if Legion::Gaia.started? || Legion::Gaia.shutdown_pending? ||
                                         Legion::Data::Local.connected? || actors.any?

    return 'unassigned worker denied, no Executive completion or preparation, clean shutdown' unless authorized

    'one Tick actor, two active turns, three idle ticks, one rollback preparation and clean shutdown'
  end

  # Only the synthetic installation may advance the scheduled fixture goal.
  def configure_timer_worker(authorized: true, **)
    require 'legion/rbac/settings'
    Legion::Settings.register_library(:gaia, Legion::Gaia::Settings.default)
    agent = Legion::Settings[:client][:name]
    Legion::Settings[:gaia][:agent_id] = agent
    return unless authorized

    config = Legion::Settings[:rbac]
    config[:roles][:fixture_goal] = { permissions: [{ resource: 'runners/agentic/executive/runners/goals/advance', actions: ['execute'] }] }
    config[:static_assignments] << { principal_id: agent, principal_type: 'worker', role: 'fixture_goal' }
  end

  def watch_executive(include_failures: false, **)
    jobs = Queue.new
    listener = Legion::Events.on('task.completed') do |event|
      jobs << event if event[:runner_class] == Legion::Extensions::Agentic::Executive::Runners::Goals.name && event[:function].to_s == 'advance'
    end
    Legion::Events.on('task.failed', &listener) if include_failures
    yield jobs
  ensure
    Legion::Events.off('task.completed', listener) if listener
    Legion::Events.off('task.failed', listener) if listener && include_failures
  end

  def observe_timer(authorized:, **)
    denied = Queue.new
    listener = Legion::Events.on('rbac.denied') do |event|
      next unless event[:principal_type] == 'worker' && event[:principal_id] == Legion::Gaia.agent_id

      denied << true if event[:resource] == 'runners/agentic/executive/runners/goals/advance' && event[:enforce]
    end
    turns = Queue.new
    observer = ::TracePoint.new(:return) do |event|
      tick = event.return_value
      turns << tick if tick.is_a?(Hash)
    end
    observer.enable(target: Legion::Gaia.method(:heartbeat))
    watch_executive do |jobs|
      HISTORIES.fetch('alpha').last(2).each_with_index do |content, index|
        result = Legion::Gaia.observe_turn(identity: 'fixture', conversation_id: 'session', exchange_id: "turn-#{index}", content: content)
        raise 'Synthetic turn rejected' unless result[:observed]
      end
      check_ticks(turns: turns)
      if authorized
        raise 'Expected exactly one completed Executive task' unless jobs.pop(timeout: 5) && jobs.empty?
      else
        raise 'Expected denied Executive work' unless denied.pop(timeout: 5) && jobs.empty?
      end
    end
    report = Legion::Gaia.mind_report(identity: 'fixture')
    prepared = report.fetch(:preparations)
    if authorized
      raise 'Idle ticks lost or duplicated preparation' unless prepared.one? && prepared.first[:focus] == 'rollback'
    else
      raise 'Denied work received preparation credit' unless prepared.empty?
    end
    raise 'Idle ticks counted as human observations' unless report[:observations] == 2
  ensure
    observer&.disable
    Legion::Events.off('rbac.denied', listener) if listener
  end

  def check_ticks(turns:, **)
    active = []
    idle = 0
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 30
    32.times do
      remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      tick = turns.pop(timeout: remaining) if remaining.positive?
      break unless remaining.positive? && tick

      if tick[:identity]
        raise 'Unexpected identity or mode' unless tick[:identity] == 'fixture' && tick[:mode] == :full_active

        active << tick[:exchange_id]
      elsif active.size == 2 && tick[:mode] == :dormant
        idle += 1
        break if idle == 3
      end
    end
    raise 'Timer did not drain both turns' unless active == %w[turn-0 turn-1] && Legion::Gaia.sensory_buffer.empty?
    raise 'Timer stopped while idle' unless idle == 3
  end

  def worker(phase:, agent:, **)
    timer_phase = %w[timer timer_denied].include?(phase)
    unless (PHASES.include?(phase) || timer_phase) && HISTORIES.key?(agent) && File.identical?(Dir.pwd, Dir.home) &&
           File.basename(Dir.pwd).start_with?('gaia-http-')
      abort 'Run without arguments'
    end
    message = timer_phase ? timer(authorized: phase == 'timer') : replay(phase: phase, agent: agent)
    $stdout.write("PASS #{agent} / #{phase} — #{message}\n")
  end

  def replay(phase:, agent:, **)
    with_host(agent: agent) do
      case phase
      when 'teach' then teach(agent: agent)
      when 'review' then review(agent: agent)
      when 'correct' then correct
      when 'verify' then verify
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.empty? || ARGV == ['--timer']
    ::GaiaPartnerSmoke.run(timer: ARGV == ['--timer'])
  else
    abort 'Run without arguments' unless ARGV.length == 2
    ::GaiaPartnerSmoke.worker(phase: ARGV.first, agent: ARGV.last)
  end
end
