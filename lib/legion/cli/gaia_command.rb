# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging/helper'
require 'thor'
require 'net/http'
require 'openssl'
require 'securerandom'
require 'legion/json'
require 'legion/cli/connection'
require 'legion/cli/error'
require 'legion/cli/output'
require 'legion/cli/owner_request'

module Legion
  module CLI
    class Gaia < Thor
      include Legion::Logging::Helper
      include Legion::CLI::OwnerRequest

      OUTCOMES = %w[helpful unhelpful cancelled resolved abandoned disconfirmed kept forgotten retry].freeze
      REVIEW_STAGES = %w[plan work verify].freeze
      REVIEW_APPROACHES = %w[checklist comparison diagnostic_questions draft].freeze
      CITATION_REASONS = %w[missing_evidence conflicting_evidence invalid_citation].freeze
      REFERENCE = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/
      CONCEPT_ID = /\A[0-9a-f]{64}\z/
      REPLACEMENT_BYTES = 320
      DREAM_STATUSES = { '202' => 'queued', '200' => 'not_due', '409' => 'unavailable', '503' => 'unavailable' }.freeze

      def self.exit_on_failure?
        true
      end

      class_option :json,       type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color,   type: :boolean, default: false, desc: 'Disable color output'
      class_option :verbose,    type: :boolean, default: false, aliases: ['-V'], desc: 'Verbose logging'
      class_option :config_dir, type: :string,  desc: 'Config directory path'
      class_option :port,       type: :numeric, default: 4567, desc: 'API port'
      class_option :host,       type: :string,  default: '127.0.0.1', desc: 'API host'
      class_option :tls, type: :boolean, default: false, desc: 'Use HTTPS (required for credentials off loopback)'
      class_option :project, type: :string, desc: 'Project name assigned by the daemon to this owner'
      class_option :identity_token_file, type: :string, desc: 'Owner-only file with a Legion human JWT'

      desc 'mind', 'Show your GAIA goals, evidence and preparations'
      def mind(**)
        owner_action do
          data = owner_request(path: '/api/gaia/mind')
          json_output? ? formatter.json(data) : show_mind(data: data)
        end
      end

      desc 'goals', 'List the goals you can inspect in the selected scope'
      def goals(**)
        owner_action do
          data = owner_request(path: '/api/gaia/goals')
          expected = options[:project] ? 'project' : 'standing'
          items = data[:goals]
          unless data[:scope] == expected && items.is_a?(Array) && items.size == data[:count] &&
                 items.all? { |entry| entry.is_a?(Hash) && entry[:id].is_a?(String) && Legion::CLI::Gaia::REFERENCE.match?(entry[:id]) }
            raise Legion::CLI::Error, 'Unexpected GAIA goal list'
          end

          next formatter.json(data) if json_output?

          formatter.header("GAIA #{expected} goals (#{items.size})")
          items.each do |item|
            labels = [goal_status_label(item: item), *item.values_at(:stage, :deliverable, :kind)].compact
            formatter.info(terminal_text(value: "#{item[:id]} [#{labels.join(' · ')}]"))
          end
        end
      end

      # Thor invokes command methods with positional arguments from ARGV.
      # These adapters pass named values into the owner operations.
      desc 'goal GOAL_ID', 'Inspect a goal and any verified work GAIA prepared'
      def goal(goal_id, **)
        inspect_goal(goal_id: goal_id)
      end

      desc 'review GOAL_ID', 'Inspect the research turns and sources behind a goal'
      option :stage, type: :string, desc: 'Show only one stage (plan, work or verify)'
      def review(goal_id, **)
        review_goal(goal_id: goal_id, stage: options[:stage])
      end

      desc 'feedback GOAL_ID OUTCOME', "Give feedback on a goal (#{Legion::CLI::Gaia::OUTCOMES.join(', ')})"
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      option :confirm, type: :boolean, default: false, desc: 'Required to forget a goal'
      def feedback(goal_id, outcome, **)
        record_goal_feedback(goal_id: goal_id, outcome: outcome)
      end

      desc 'concepts', 'List your learned concepts and tentative hypotheses'
      option :limit, type: :numeric, default: 20, desc: 'Show 1 to 100 items'
      def concepts(**)
        owner_action do
          limit = options[:limit]
          raise Legion::CLI::Error, 'Limit must be a whole number from 1 to 100' unless limit.is_a?(Integer) && limit.between?(1, 100)

          data = owner_request(path: "/api/gaia/concepts?limit=#{limit}")
          raise Legion::CLI::Error, 'Unexpected GAIA concepts response' unless data[:concepts].is_a?(Array)

          json_output? ? formatter.json(data) : show_concepts(data: data)
        end
      end

      desc 'concept CONCEPT_ID', 'Inspect one item GAIA learned about you'
      def concept(concept_id, **)
        inspect_concept(concept_id: concept_id)
      end

      desc 'confirm CONCEPT_ID', 'Confirm one tentative concept'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      def confirm(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'confirmed')
      end

      desc 'correct CONCEPT_ID', 'Replace one concept with a single line from standard input'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      def correct(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'corrected')
      end

      desc 'reject CONCEPT_ID', 'Tell GAIA this concept is inaccurate'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      def reject(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'rejected')
      end

      desc 'keep CONCEPT_ID', 'Keep this concept and clear a pending forget request'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this request'
      def keep(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'kept')
      end

      desc 'forget CONCEPT_ID', 'Forget this concept after explicit confirmation'
      option :confirm, type: :boolean, default: false, desc: 'Required to forget a concept'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this request'
      def forget(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'forgotten')
      end

      desc 'status', 'Show GAIA cognitive coordination status'
      def status(**)
        out  = formatter
        data = api_get('/api/gaia/status')

        if data.nil?
          show_not_running(out)
        elsif json_output?
          out.json(data)
        else
          show_status(out, data)
        end
      end
      default_task :status

      desc 'channels', 'List registered GAIA communication channels'
      def channels(**)
        out  = formatter
        data = api_get('/api/gaia/channels')

        if data.nil?
          show_not_running(out)
          return
        end

        if json_output?
          out.json(data)
          return
        end

        channels_list = data[:channels] || []
        out.header("GAIA Channels (#{channels_list.size})")
        if channels_list.empty?
          puts '  No channels registered.'
        else
          channels_list.each do |ch|
            status_str = ch[:started] ? 'active' : 'stopped'
            caps = ch[:capabilities]&.any? ? " [#{ch[:capabilities].join(', ')}]" : ''
            puts "  #{ch[:id]} (#{ch[:type] || 'unknown'}) - #{status_str}#{caps}"
          end
        end
      end

      desc 'buffer', 'Show sensory buffer status'
      def buffer(**)
        out  = formatter
        data = api_get('/api/gaia/buffer')

        if data.nil?
          show_not_running(out)
          return
        end

        unless data.is_a?(Hash) && data[:depth].is_a?(Integer) && data[:depth] >= 0 && [true, false].include?(data[:empty])
          out.error('GAIA buffer status is unavailable')
          raise SystemExit, 1
        end

        if json_output?
          out.json(data)
          return
        end

        out.header('GAIA Sensory Buffer')
        out.detail({
                     'Depth'    => data[:depth].to_s,
                     'Empty'    => data[:empty].to_s,
                     'Max Size' => (data[:max_size] || 'unknown').to_s
                   })
      end

      desc 'sessions', 'Show active session count'
      def sessions(**)
        out  = formatter
        data = api_get('/api/gaia/sessions')

        if data.nil?
          show_not_running(out)
          return
        end

        if json_output?
          out.json(data)
          return
        end

        out.header('GAIA Sessions')
        out.detail({
                     'Active Sessions' => (data[:count] || 0).to_s,
                     'System Active'   => (data[:active] || false).to_s
                   })
      end

      no_commands do
        def formatter(**)
          @formatter ||= Legion::CLI::Output::Formatter.new(
            json:  json_output?,
            color: !(options[:no_color] || parent_options&.[](:no_color))
          )
        end

        # Both explicit CLI entry points share the authenticated owner client.
        # A submission is an acknowledgment, never a completed review.
        def request_dream(out:, wait: false, history: false, **)
          if history
            raise Legion::CLI::Error, 'Choose either --history or --wait' if wait

            show_dream_history(out: out, data: owner_request(path: '/api/gaia/dream'))
            return true
          end
          if wait
            timing = dream_wait_settings
            previous = dream_progress[:last_attempt_at]
          end
          receipt = dream_receipt
          receipt[:review] = await_dream(previous: previous, **timing) if receipt[:requested] && wait
          show_dream(out: out, receipt: receipt)
          receipt[:status] != 'unavailable' && receipt.dig(:review, :last_outcome) != 'deferred'
        rescue Legion::CLI::Error => e
          handle_exception(e, level: :warn, operation: :dream_review)
          out.error(e.message)
          false
        end

        def dream_receipt(**)
          receipt = owner_request(path: '/api/gaia/dream', payload: {}, statuses: Legion::CLI::Gaia::DREAM_STATUSES)
          queued = receipt[:status] == 'queued'
          raise Legion::CLI::Error, 'Invalid GAIA review acknowledgment' unless receipt[:requested] == queued && receipt[:reason].is_a?(String)

          dream_fields(data: receipt.slice(:requested, :status, :reason, :next_due_at))
        end

        def dream_progress(remaining: nil, **)
          report = owner_request(path: '/api/gaia/mind', remaining: remaining)
          activity = report[:activity]
          review = activity[:dream] if activity.is_a?(Hash)
          raise Legion::CLI::Error, 'GAIA did not report review progress' unless review.is_a?(Hash) && review.key?(:last_attempt_at)

          dream_fields(data: review.slice(:last_attempt_at, :last_outcome, :status, :reason, :next_due_at))
        end

        private

        def show_dream_history(out:, data:, **)
          rows = data[:entries]
          unless data[:available] == true && rows.is_a?(Array) && data[:reviews].is_a?(Integer) && data[:reviews] >= rows.size
            raise Legion::CLI::Error, 'Invalid GAIA dream history'
          end

          entries = rows.map { |entry| dream_history_entry(entry: entry) }
          return out.json({ data: data.slice(:available, :reviews).merge(entries: entries) }) if out.json_mode
          return out.info('No retained dream narration for this context.') if entries.empty?

          entries.each do |entry|
            out.header([entry[:recorded_at], entry[:source], entry[:disposition]].join(' · '))
            out.info(terminal_text(value: entry[:narrative], multiline: true))
          end
        end

        def dream_history_entry(entry:, **)
          valid = entry.is_a?(Hash) && entry[:recorded_at].is_a?(String) && %w[llm mechanical].include?(entry[:source]) &&
                  %w[reviewed proposed].include?(entry[:disposition]) && entry[:categories].is_a?(Array) &&
                  entry[:categories].all? { |field| field.is_a?(String) && field.match?(/\A[a-z_]+\z/) } &&
                  entry[:narrative].is_a?(String) && !entry[:narrative].strip.empty?
          raise Legion::CLI::Error, 'Invalid GAIA dream entry' unless valid

          labels = dream_fields(data: entry.slice(:recorded_at, :source, :disposition))
          labels.merge(entry.slice(:categories, :narrative))
        end

        # The chat tool may relay labels and UTC timestamps, never journal
        # prose, an internal operation ID or another part of the owner report.
        def dream_fields(data:, **)
          data.each do |field, value|
            next if field == :requested || value.nil?

            pattern = field.to_s.end_with?('_at') ? /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z\z/ : /\A[a-z_]{1,48}\z/
            raise Legion::CLI::Error, 'Invalid GAIA review status' unless value.is_a?(String) && pattern.match?(value)
          end
        end

        def dream_wait_settings(**)
          require 'legion/gaia/settings'
          policy = Legion::Settings[:gaia][:channels][:cli]
          Legion::Gaia::Settings.validate_cli!(policy: policy)
          { timeout: policy[:review_wait_timeout].to_f, interval: policy[:review_poll_interval].to_f }
        rescue ArgumentError => e
          raise Legion::CLI::Error, e.message, cause: nil
        end

        def await_dream(previous:, timeout:, interval:, **)
          deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + timeout
          while (remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)).positive?
            review = dream_progress(remaining: remaining)
            remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            break unless remaining.positive?

            # Queue admission may advance the deferral clock before narration.
            active = review[:status] == 'running' || %w[queued narrating].include?(review[:reason])
            newer = review[:last_attempt_at].to_s > previous.to_s
            return review if !active && newer && %w[reviewed proposed deferred].include?(review[:last_outcome])

            sleep([interval, remaining].min)
          end
          raise Legion::CLI::Error, 'Review was queued, but no new attempt was confirmed. Check legion gaia mind.'
        end

        def show_dream(out:, receipt:, **)
          return out.json({ data: receipt }) if out.json_mode

          if receipt[:review]
            result = activity_text(item: receipt[:review], fields: %i[last_outcome last_attempt_at])
            out.info("Latest dream review · #{result}")
          elsif receipt[:requested]
            out.info('Dream review queued. Check legion gaia mind for the result.')
          else
            message = activity_text(item: receipt, fields: %i[status reason next_due_at])
            receipt[:status] == 'unavailable' ? out.error("Dream review · #{message}") : out.info("Dream review · #{message}")
          end
        end

        def inspect_goal(goal_id:, **)
          owner_action do
            validate_reference!(id: goal_id)
            data = owner_request(path: "/api/gaia/goals/#{goal_id}")
            item = owner_item(data: data, key: :goal, id: goal_id)
            item = item.except(:artifact) unless verified_work?(item: item)
            json_output? ? formatter.json(item) : show_goal(item: item)
          end
        end

        def review_goal(goal_id:, stage:, **)
          owner_action do
            validate_reference!(id: goal_id)
            raise Legion::CLI::Error, 'Choose plan, work or verify for --stage' if stage && !Legion::CLI::Gaia::REVIEW_STAGES.include?(stage)

            path = ["/api/gaia/goals/#{goal_id}/review", stage].compact.join('/')
            guidance = if options[:project]
                         "Check its status with legion gaia goal #{goal_id} --project #{options[:project]}"
                       else
                         'Check its status with legion gaia mind.'
                       end
            data = owner_request(path: path, conflict: "Research is unavailable for this goal. #{guidance}")
            goal = owner_item(data: data, key: :goal, id: goal_id)
            expected = options[:project] ? 'project' : 'standing'
            raise Legion::CLI::Error, 'GAIA returned a different research scope' unless goal[:scope] == expected
            raise Legion::CLI::Error, 'Research for this goal is on hold.' if paused?(item: goal)

            validate_review!(data: data, stage: stage)
            json_output? ? formatter.json(data) : show_review(goal: goal, data: data)
          end
        end

        def validate_review!(data:, stage:, **)
          goal = data[:goal]
          raise Legion::CLI::Error, 'Invalid GAIA review goal' unless [true, false].include?(goal[:verified]) && goal.values_at(:status, :stage).all?(String)

          steps = data[:steps]
          valid = data[:research_status].is_a?(String) && steps.is_a?(Array) && steps.all? do |step|
            step.is_a?(Hash) && Legion::CLI::Gaia::REVIEW_STAGES.include?(step[:stage]) &&
              step[:status].is_a?(String) && step[:turns].is_a?(Array) &&
              review_references?(references: step.fetch(:references, [])) &&
              review_calls?(step: step, data: data) &&
              step[:turns].all? { |turn| review_turn?(turn: turn, stage: step[:stage]) }
          end
          raise Legion::CLI::Error, 'Invalid GAIA goal review' unless valid
          raise Legion::CLI::Error, 'GAIA returned a different research stage' if stage && (!steps.one? || steps.first[:stage] != stage)
        end

        # The owner response can retain call receipts after the underlying findings are retired.
        def review_calls?(step:, data:, **)
          return true unless step.key?(:calls)

          goal = data[:goal]
          return false unless blocked_evidence?(item: goal) && %w[standing project].include?(goal[:scope])
          return false unless data[:research_status] == 'withheld' && data[:research_withheld] == true
          return false unless step[:turns].empty? && step.fetch(:references, []).empty? && step[:calls].is_a?(Array)

          require 'legion/extensions/agentic/executive/settings'
          step[:calls].all? { |call| review_call?(call: call, stage: step[:stage]) }
        end

        def review_call?(call:, stage:, **)
          return false unless call.is_a?(Hash) && call.size == 6 && call[:id].is_a?(String) && call[:id].match?(/\A[0-9a-f]{64}\z/)
          return false unless call.values_at(:attempt, :round).all? { |number| number.is_a?(Integer) && number.positive? }
          return false unless Legion::Extensions::Agentic::Executive::RESEARCH_OPERATIONS.value?(call[:tool])
          return false unless %w[observed no_evidence unavailable rejected].include?(call[:status])

          %w[blocked deferred retry].include?(call[:outcome]) ||
            { 'plan' => %w[planned], 'work' => %w[drafted], 'verify' => %w[ready replan] }.fetch(stage).include?(call[:outcome])
        end

        def review_turn?(turn:, stage:, **)
          return false unless turn.is_a?(Hash) && turn[:stage] == stage
          return false unless turn.values_at(:id, :action, :status, :summary, :outcome).all?(String)
          return false unless turn.values_at(:question, :tool, :assessment).compact.all?(String)
          return false unless turn.values_at(:round, :attempt).all? { |number| number.is_a?(Integer) && number.positive? }
          return false unless turn[:duration_ms].is_a?(Integer) && !turn[:duration_ms].negative?
          return false unless turn[:provided_to].is_a?(Array) && turn[:provided_to].all?(String)

          review_sources?(sources: turn[:sources])
        end

        def review_references?(references:, **)
          references.is_a?(Array) && references.all? do |reference|
            reference.is_a?(Hash) && reference.values_at(:id, :tool).all?(String) && review_sources?(sources: reference[:sources])
          end
        end

        def review_sources?(sources:, **)
          sources.is_a?(Array) && sources.all? do |source|
            source.is_a?(Hash) && (source[:id].is_a?(String) || source[:id].is_a?(Integer)) && source[:digest].is_a?(String)
          end
        end

        def record_goal_feedback(goal_id:, outcome:, **)
          owner_action do
            validate_reference!(id: goal_id)
            raise Legion::CLI::Error, "Choose one of #{Legion::CLI::Gaia::OUTCOMES.join(', ')}" unless Legion::CLI::Gaia::OUTCOMES.include?(outcome)

            payload = { outcome: outcome, evidence_id: evidence_id }
            payload[:confirm] = confirmation! if outcome == 'forgotten'
            data = owner_request(path: "/api/gaia/goals/#{goal_id}/feedback", payload: payload)
            verify_recorded!(data: data)
            if json_output?
              formatter.json(data.merge(evidence_id: payload[:evidence_id]))
            else
              formatter.success("Recorded #{outcome} for #{goal_id} (#{payload[:evidence_id]})")
            end
          end
        end

        def inspect_concept(concept_id:, **)
          owner_action do
            validate_concept!(id: concept_id)
            data = owner_request(path: "/api/gaia/concepts/#{concept_id}")
            item = owner_item(data: data, key: :concept, id: concept_id)
            json_output? ? formatter.json(item) : show_concept(item: item)
          end
        end

        def json_output?
          options[:json] || parent_options&.[](:json)
        end

        def owner_action
          prepare_output
          yield
        rescue Legion::CLI::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA command rejected') do |failure|
            handle_exception(failure, level: :warn, operation: :gaia_command, error_class: failure.error_class)
          end
          formatter.error(e.message)
          raise SystemExit, 1, cause: nil
        end

        def validate_reference!(id:, **)
          raise Legion::CLI::Error, 'Invalid goal or evidence ID' unless id.is_a?(String) && Legion::CLI::Gaia::REFERENCE.match?(id)

          id
        end

        def validate_concept!(id:, **)
          raise Legion::CLI::Error, 'Use a full concept ID from the personal report' unless id.is_a?(String) && Legion::CLI::Gaia::CONCEPT_ID.match?(id)
        end

        def evidence_id
          validate_reference!(id: options[:evidence_id] || SecureRandom.uuid)
        end

        def confirmation!
          raise Legion::CLI::Error, 'Forgetting requires --confirm' unless options[:confirm] == true

          true
        end

        def owner_item(data:, key:, id:, **)
          item = data[key]
          raise Legion::CLI::Error, 'GAIA returned a different item' unless item.is_a?(Hash) && item[:id] == id

          item
        end

        def verify_recorded!(data:, **)
          raise Legion::CLI::Error, 'Feedback was not recorded' unless data[:recorded] == true
        end

        def concept_feedback(id:, outcome:, **)
          owner_action do
            validate_concept!(id: id)
            payload = { evidence_id: evidence_id }
            path = "/api/gaia/concepts/#{id}"
            if outcome == 'forgotten'
              payload[:confirm] = confirmation!
            else
              path += '/feedback'
              payload[:outcome] = outcome
            end
            data = owner_request(path: path, payload: payload, delete: outcome == 'forgotten') do
              payload[:replacement] = read_replacement if outcome == 'corrected'
            end
            verify_recorded!(data: data)
            # Return an acknowledgment only. Replacement text belongs to the owner.
            if json_output?
              formatter.json({ recorded: true, outcome: outcome, concept_id: id, evidence_id: payload[:evidence_id] })
            else
              formatter.success("Concept #{outcome} (#{payload[:evidence_id]})")
            end
          end
        end

        def read_replacement
          limit = Legion::CLI::Gaia::REPLACEMENT_BYTES + 3
          input = if $stdin.tty?
                    require 'io/console'
                    $stderr.print 'Replacement (hidden)> '
                    line = $stdin.noecho { $stdin.gets(limit) }
                    $stderr.puts
                    line
                  else
                    $stdin.read(limit)
                  end
          value = input.to_s.dup.force_encoding(Encoding::UTF_8).chomp
          unless value.valid_encoding? && value.bytesize.between?(1, Legion::CLI::Gaia::REPLACEMENT_BYTES) && value.match?(/\S/) &&
                 !value.match?(/[[:cntrl:]]/)
            raise Legion::CLI::Error, "Use one nonempty UTF-8 line of at most #{Legion::CLI::Gaia::REPLACEMENT_BYTES} bytes"
          end

          value
        rescue IOError, SystemCallError
          raise Legion::CLI::Error, 'Could not read the replacement', cause: nil
        end

        def show_mind(data:, **)
          candidates = [data[:selected_pursuit], data[:selected_goal]].compact
          goals = Array(data[:goals]) + Array(data[:pursuits])
          held_ids = (goals + candidates).filter_map { |item| item[:id] if paused?(item: item) }
          selected = candidates.find { |item| !held_ids.include?(item[:id]) }
          scopes = data[:scopes].is_a?(Hash) ? data[:scopes] : {}
          formatter.header(scopes[:goals] == 'standing' ? 'GAIA partner report · standing goals and decisions' : 'GAIA partner report')
          preferences = data.fetch(:preferences, {}).map { |key, value| "#{key}=#{value}" }
          formatter.detail({
                             'Observed turns' => data[:observations],
                             'Current goal'   => terminal_text(value: selected&.dig(:content) || selected&.dig(:objective) || 'No active goal'),
                             'Evidence'       => selected ? evidence_count(item: selected) : 0,
                             'Preferences'    => preferences.empty? ? 'None yet' : terminal_text(value: preferences.join(', ')),
                             'Concepts'       => Array(data[:concepts]).length,
                             'Hypotheses'     => Array(data[:hypotheses]).length
                           })
          show_understanding(summary: data[:understanding])
          show_explanations(data: data)
          show_agenda(data: data, held_ids: held_ids)
          show_activity(activity: data[:activity], scopes: scopes)
        end

        def show_activity(activity:, scopes:, **)
          return unless activity.is_a?(Hash)

          dream, work = activity.values_at(:dream, :work)
          rows = {}
          if dream.is_a?(Hash) && !dream.empty?
            last = activity_text(item: dream, fields: %i[last_outcome last_attempt_at])
            rows['Last dream review'] = last.empty? ? 'None yet' : last
            rows['Next review'] = activity_text(item: dream, fields: %i[status reason next_due_at])
          end
          if work.is_a?(Hash) && !work.empty?
            rows['Work'] = activity_text(item: work, fields: %i[status reason next_due_at])
            rows['Active goals'] = work[:active_goals] if work[:active_goals].is_a?(Integer)
            rows['Pending measurements'] = work[:pending_measurements] if work[:pending_measurements].is_a?(Integer)
            rows['Selected check'] = activity_text(item: work, fields: %i[focus method]) if work[:focus]
          end
          rows.merge!(learning_goal_rows(goal: activity[:learning_goal]))
          rows.delete_if { |_key, value| value == '' }
          return if rows.empty?

          formatter.header(scopes[:activity] == 'current_project' ? 'Current project activity' : 'Activity')
          formatter.detail(rows)
        end

        def learning_goal_rows(goal:, **)
          return {} unless goal.is_a?(Hash) && goal[:method] == 'clarification'
          return {} unless goal.values_at(:objective, :question, :countercheck).all?(String)

          rows = {
            'Learning goal' => terminal_text(value: goal[:objective]),
            'Question'      => terminal_text(value: goal[:question]),
            'Countercheck'  => terminal_text(value: goal[:countercheck]),
            'Next action'   => activity_text(item: goal, fields: %i[status next_action])
          }
          rows['Observations supporting this question'] = goal[:evidence_count] if goal[:evidence_count].is_a?(Integer)
          rows
        end

        def activity_text(item:, fields:, **)
          fields.filter_map do |key|
            value = item[key]
            next unless value.is_a?(String) && !value.strip.empty?

            terminal_text(value: value.tr('_', ' '))
          end.join(' · ')
        end

        def show_explanations(data:, **)
          Array(data.dig(:decision, :reasons)).each { |reason| formatter.info("Why · #{terminal_text(value: reason)}") }
          Array(data[:anticipations]).each do |prediction|
            subject = prediction[:task].to_s.tr('_', ' ')
            signal = prediction[:focus] || 'uncertain'
            history = "#{prediction[:support]} of #{prediction[:opportunities]} conversations"
            formatter.info(terminal_text(value: "Expected follow-up for #{subject} · #{signal} (#{history})"))
          end
        end

        def show_agenda(data:, held_ids:, **)
          (Array(data[:concepts]) + Array(data[:hypotheses])).each do |item|
            show_hold(item: item, kind: :concept) if forget_pending?(item: item)
          end
          Array(data[:goals]).each do |goal|
            next show_hold(item: goal, kind: :goal) if held_ids.include?(goal[:id])

            formatter.info(terminal_text(value: "#{goal[:id]} [#{goal_status_label(item: goal)}] #{goal[:content]}#{agenda_note(item: goal)}"))
          end
          Array(data[:preparations]).each do |item|
            next if held_ids.include?(item[:goal_id])

            formatter.info(terminal_text(value: "Prepared for #{item[:goal_id]} — #{item[:first_check]}"))
          end
          Array(data[:pursuits]).each do |item|
            next show_hold(item: item, kind: :goal) if held_ids.include?(item[:id])

            label = item[:objective] || item[:topic]
            formatter.info(terminal_text(value: "#{item[:id]} [#{goal_status_label(item: item)} · #{item[:stage]}] #{label}#{agenda_note(item: item)}"))
            show_withheld_work(item: item)
          end
        end

        # A stored ready state can outlive its evidence. Keep the original status in JSON.
        def goal_status_label(item:, **)
          return 'on hold' if paused?(item: item)
          return 'work withheld' if item[:status] == 'ready' && item[:verified] == false

          item[:status]
        end

        def agenda_note(item:, **)
          outcome = recorded_outcome(item: item)
          return " · outcome #{outcome}" unless outcome.empty?
          return '' unless item.values_at(:status, :stage) == %w[ready feedback] && verified_work?(item: item)

          ' · work ready for review'
        end

        def recorded_outcome(item:, **)
          return '' if paused?(item: item)

          activity_text(item: item, fields: %i[outcome])
        end

        def show_understanding(summary:, **)
          return unless summary.is_a?(Hash) && summary[:status].is_a?(String)

          status = terminal_text(value: summary[:status])
          reason = terminal_text(value: summary[:reason])
          status = 'partial review' if status == 'partial'
          status = "#{status} (#{reason})" unless reason.empty?
          formatter.info("Understanding · #{status} · #{summary[:interpreted].to_i} interpreted · #{summary[:fallback].to_i} fallback")
        end

        def show_concepts(data:, **)
          items = data[:concepts]
          formatter.header("GAIA concepts (#{items.size} of #{data[:total].to_i})")
          formatter.info('No concepts yet.') if items.empty?
          items.each do |item|
            label = item[:tentative] ? 'hypothesis' : item[:kind]
            label = "#{label} · on hold pending a forget decision" if forget_pending?(item: item)
            formatter.info(terminal_text(value: "#{item[:id]} [#{label}] #{item[:topic]} · #{item[:value]}"))
          end
        end

        def show_concept(item:, **)
          formatter.header(item[:tentative] ? 'GAIA hypothesis' : 'GAIA concept')
          formatter.detail({
                             'ID'         => terminal_text(value: item[:id]),
                             'Topic'      => terminal_text(value: item[:topic]),
                             'Value'      => terminal_text(value: item[:value]),
                             'Kind'       => terminal_text(value: item[:kind]),
                             'Scope'      => terminal_text(value: item[:scope]),
                             'Source'     => terminal_text(value: item[:source]),
                             'Confidence' => terminal_text(value: item[:confidence]),
                             'Evidence'   => evidence_count(item: item)
                           })
          show_hold(item: item, kind: :concept) if forget_pending?(item: item)
        end

        def forget_pending?(item:, **)
          item[:forget_pending] == true
        end

        def paused?(item:, **)
          forget_pending?(item: item) || item[:paused] == true
        end

        def show_hold(item:, kind:, **)
          if kind == :goal && !forget_pending?(item: item)
            return formatter.warn("Goal #{terminal_text(value: item[:id])} is paused. Review the concept on hold.")
          end

          choices = if kind == :concept
                      'keep ID or forget ID --confirm'
                    else
                      'feedback ID kept or feedback ID forgotten --confirm'
                    end
          formatter.warn("#{kind.capitalize} #{terminal_text(value: item[:id])} is on hold. In legion gaia, choose #{choices}.")
        end

        def evidence_count(item:, **)
          item.key?(:evidence_count) ? item[:evidence_count].to_i : Array(item[:evidence_ids]).length
        end

        def verified_work?(item:, **)
          !paused?(item: item) && item[:verified] == true && %w[ready completed].include?(item[:status]) &&
            %w[feedback closed].include?(item[:stage]) && item[:artifact].is_a?(Hash)
        end

        def blocked_evidence?(item:, **)
          item[:requires_evidence] == true && item[:verified] == false && item.values_at(:status, :stage) == %w[blocked closed] &&
            !paused?(item: item) && item[:review_status] != 'withheld' && [nil, 'current'].include?(item[:source_status])
        end

        # A source refresh is distinct from a withheld review or a completed judgment.
        def source_recheck?(item:, **)
          item[:source_status] == 'withheld' && item[:requires_evidence] == true &&
            !item.key?(:review_status) && !item.key?(:reason) && !item.key?(:outcome)
        end

        def blocked_work_message(item:, **)
          return "Work blocked · #{item[:reason].tr('_', ' ')}" if blocked_evidence?(item: item) && Legion::CLI::Gaia::CITATION_REASONS.include?(item[:reason])
          return unless item.values_at(:status, :stage, :verified, :requires_review) == ['blocked', 'closed', false, true]
          return unless item[:outcome].nil? && [nil, 'current'].include?(item[:source_status])
          return unless [nil, 'standing', 'project'].include?(item[:scope])

          case item[:reason]
          when 'missing_review' then 'Work blocked · required review missing'
          when 'invalid_review' then 'Work blocked · required review could not be validated'
          end
        end

        # Completed work can explain why it is hidden. Only a current
        # owner response can offer another attempt, including in a project.
        def show_withheld_work(item:, **)
          return if paused?(item: item)

          message = blocked_work_message(item: item)
          return formatter.warn(message) if message
          return if item.key?(:deliverable) && !Legion::CLI::Gaia::REVIEW_APPROACHES.include?(item[:deliverable])
          return unless item[:verified] == false

          ready = item.values_at(:status, :stage) == %w[ready feedback]
          return unless ready || item.values_at(:status, :stage) == %w[completed closed]

          valid_id = item[:id].is_a?(String) && Legion::CLI::Gaia::REFERENCE.match?(item[:id])
          retryable = ready && valid_id && item[:next_action] == 'retry'
          if retryable && source_recheck?(item: item)
            formatter.warn('Work withheld because its sources need to be checked again.')
          else
            return if item[:source_status] && item[:source_status] != 'current'
            return unless item[:reason] == 'unsupported_details' && item[:review_status] == 'withheld'

            if item[:deliverable] == 'checklist'
              formatter.warn('Checklist withheld because the cited sources do not support all its details.')
            else
              formatter.warn('Work withheld because GAIA could not verify a numeric limit.')
            end
          end
          return unless retryable

          project = item[:scope] == 'project' && options[:project] ? " --project #{options[:project]}" : ''
          formatter.info("To try again, run legion gaia feedback #{item[:id]} retry#{project}")
        end

        def show_goal(item:, **)
          formatter.header('GAIA goal')
          fields = {
            'ID'          => terminal_text(value: item[:id]),
            'Status'      => terminal_text(value: goal_status_label(item: item)),
            'Stage'       => terminal_text(value: item[:stage]),
            'Outcome'     => recorded_outcome(item: item),
            'Objective'   => terminal_text(value: item[:objective] || item[:content]),
            'Why'         => terminal_text(value: item[:why]),
            'Benefit'     => terminal_text(value: item[:benefit]),
            'Approach'    => terminal_text(value: item[:approach]),
            'Evidence'    => evidence_count(item: item),
            'Constraints' => terminal_text(value: item[:constraint_count]),
            'Replans'     => terminal_text(value: item[:replans])
          }
          formatter.detail(fields.reject { |_, value| value == '' })
          show_hold(item: item, kind: :goal) if paused?(item: item)
          show_withheld_work(item: item)
          unless paused?(item: item) || item[:reason] == 'unsupported_details'
            project = item[:scope] == 'project' && options[:project] ? " --project #{options[:project]}" : ''
            formatter.info("Inspect research turns with legion gaia review #{terminal_text(value: item[:id])}#{project}") if item[:stage]
            if item[:status] == 'blocked' && item[:origin] == 'self' && item[:next_action] == 'retry'
              formatter.info('Work stopped before it passed review. To try again, use legion gaia feedback GOAL_ID retry.')
            end
          end
          if verified_work?(item: item) && item[:review_basis] == 'model_and_text_checks'
            formatter.info('Reviewed against the plan and quoted text. Check factual claims before relying on them.')
          end
          show_plan(label: 'Steps', rows: item[:steps])
          show_plan(label: 'Verification criteria', rows: item[:criteria])
          artifact = item[:artifact]
          return unless verified_work?(item: item)

          formatter.header(terminal_text(value: artifact[:title]))
          formatter.info(terminal_text(value: artifact[:body], multiline: true))
        end

        def show_plan(label:, rows:, **)
          return unless rows.is_a?(Array) && !rows.empty?

          formatter.header(label)
          rows.each_with_index { |row, index| formatter.info("#{index + 1}. #{terminal_text(value: row)}") }
        end

        def show_review(goal:, data:, **)
          formatter.header('GAIA goal research')
          fields = {
            'Goal'      => terminal_text(value: goal[:id]),
            'Objective' => terminal_text(value: goal[:objective]),
            'Scope'     => activity_text(item: goal, fields: %i[scope]),
            'Progress'  => activity_text(item: goal.merge(status: goal_status_label(item: goal)), fields: %i[status stage]),
            'Approach'  => activity_text(item: goal, fields: %i[approach]),
            'Attempts'  => terminal_text(value: goal[:attempts]),
            'Replans'   => terminal_text(value: goal[:replans]),
            'Verified'  => goal[:verified],
            'Outcome'   => activity_text(item: goal, fields: %i[outcome])
          }
          formatter.detail(fields.reject { |_, value| value.nil? || value == '' })
          show_withheld_work(item: goal)
          show_selection(goal: goal, data: data) if goal[:selection]
          case data[:research_status]
          when 'disabled' then return formatter.info('Research is disabled.')
          when 'withheld'
            data[:steps].each { |step| show_review_calls(step: step) }
            return formatter.info('Research details are unavailable in this context.')
          when 'legacy' then formatter.info('Only source references were retained for this earlier work.')
          end
          formatter.info('Some research is unavailable in this context.') if data[:research_withheld] == true
          return formatter.info('No research turns recorded for this goal.') if data[:steps].empty?

          data[:steps].each do |step|
            turns = step[:turns]
            references = step.fetch(:references, [])
            label = activity_text(item: step, fields: %i[status])
            formatter.spacer
            formatter.header("#{step[:stage].capitalize} · #{label} · #{turns.size} #{turns.one? ? 'turn' : 'turns'}")
            formatter.info('No research turns available for this stage.') if turns.empty? && references.empty?
            turns.each { |turn| show_research_turn(turn: turn) }
            references.each do |reference|
              formatter.info(terminal_text(value: "#{reference[:tool]} · #{reference[:id]}"))
              show_review_sources(sources: reference[:sources])
            end
          end
        end

        def show_review_calls(step:, **)
          step.fetch(:calls, []).each do |call|
            status = activity_text(item: call, fields: %i[status])
            formatter.info("#{step[:stage].capitalize} · Attempt #{call[:attempt]} · Round #{call[:round]} · #{call[:tool]} · #{status}")
            formatter.detail({ 'Stage outcome' => call[:outcome], 'Call ID' => call[:id] }, indent: 2)
          end
        end

        def show_selection(goal:, data:, **)
          return if options[:stage] || goal[:scope] != 'standing' || data[:research_withheld]
          return if data[:research_status] == 'withheld' || goal.values_at(:review_status, :source_status).include?('withheld')

          summary = goal[:selection]
          return unless summary.is_a?(Hash) && selection_ratings?(summary: summary)

          before = summary[:reviewed_approach]
          after = goal[:approach]
          return unless [before, after].all? { |name| Legion::CLI::Gaia::REVIEW_APPROACHES.include?(name) }

          previous, current = [before, after].map { |name| name.tr('_', ' ') }
          if summary[:basis] == 'revised_after_feedback'
            return if before == after || summary[:helpful].positive?

            formatter.info("After your feedback, GAIA switched from #{previous} to #{current}.")
          elsif summary[:basis] == 'human_benefit'
            formatter.info(before == after ? "GAIA kept the #{current} approach." : "Earlier work used #{previous}. This goal uses #{current}.")
          else
            return
          end
          formatter.detail({
                             'Previous verified results' => summary[:verified_results],
                             'Your ratings'              => "#{summary[:helpful]} helpful · #{summary[:unhelpful]} unhelpful",
                             'Last rating'               => summary[:latest_outcome]
                           })
        end

        def selection_ratings?(summary:, **)
          count, helpful, unhelpful = summary.values_at(:verified_results, :helpful, :unhelpful)
          return false unless count.is_a?(Integer) && count.positive?
          return false unless [helpful, unhelpful].all? { |n| n.is_a?(Integer) && n.between?(0, count) }
          return false unless helpful + unhelpful == count

          (summary[:latest_outcome] == 'helpful' && helpful.positive?) || (summary[:latest_outcome] == 'unhelpful' && unhelpful.positive?)
        end

        def show_research_turn(turn:, **)
          action = terminal_text(value: turn[:tool] || turn[:action])
          status = activity_text(item: turn, fields: %i[status])
          formatter.info(["Attempt #{turn[:attempt]}", "Turn #{turn[:round]}", action, status, "#{turn[:duration_ms]} ms"].uniq.join(' · '))
          fields = {
            'Question'    => terminal_text(value: turn[:question]),
            'Result'      => terminal_text(value: turn[:summary]),
            'Assessment'  => activity_text(item: turn, fields: %i[assessment]),
            'Provided to' => terminal_text(value: turn[:provided_to].join(', ')),
            'Turn ID'     => terminal_text(value: turn[:id])
          }
          fields['Stage outcome'] = activity_text(item: turn, fields: %i[outcome]) unless turn[:outcome] == turn[:status]
          fields['Current plan'] = true if turn[:current_plan] == true
          fields['Current draft'] = true if turn[:current_draft] == true
          formatter.detail(fields.reject { |_, value| value == '' }, indent: 2)
          show_review_sources(sources: turn[:sources])
        end

        def show_review_sources(sources:, **)
          sources.each do |source|
            formatter.detail({ 'Source' => terminal_text(value: source[:id]), 'Digest' => terminal_text(value: source[:digest]) }, indent: 4)
          end
        end

        # The report may contain arbitrary text in any language. Never send
        # agent-proposed ANSI control sequences or bidi overrides to the shell.
        def terminal_text(value:, multiline: false, **)
          value.to_s.gsub(/[[:cntrl:]\u202a-\u202e\u2066-\u2069]/) { |ch| multiline && ch == "\n" ? ch : ' ' }
        end

        def api_get(path)
          prepare_output
          return owner_request(path: path) if options[:identity_token_file] || options[:project]

          http = Net::HTTP.new(options[:host], options[:port])
          http.use_ssl = true if options[:tls]
          http.open_timeout = 3
          http.read_timeout = 5
          response = http.get(path)
          parsed   = Legion::JSON.load(response.body)
          parsed.is_a?(Hash) ? (parsed[:data] || parsed) : nil
        rescue Legion::CLI::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA command rejected') do |failure|
            handle_exception(failure, level: :warn, operation: :gaia_command, error_class: failure.error_class)
          end
          formatter.error(e.message)
          raise SystemExit, 1, cause: nil
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError, SocketError, Legion::JSON::ParseError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA API unavailable') do |failure|
            handle_exception(failure, level: :warn, operation: :gaia_api_read, error_class: failure.error_class)
          end
          nil
        end

        def show_not_running(out)
          if json_output?
            out.json({ started: false, error: 'daemon not running' })
          else
            out.header('GAIA Status')
            out.warn('Legion daemon not running (connection refused)')
          end
        end

        def show_status(out, data)
          out.header('GAIA Status')
          details = {
            'Mode'       => (data[:mode] || 'unknown').to_s,
            'Started'    => data[:started].to_s,
            'Buffer'     => (data[:buffer_depth] || 0).to_s,
            'Sessions'   => (data[:sessions] || 0).to_s,
            'Extensions' => "#{data[:extensions_loaded]}/#{data[:extensions_total]} loaded",
            'Phases'     => "#{data[:wired_phases]} wired"
          }
          out.detail(details)

          channels_list = data[:active_channels] || []
          out.spacer
          out.header("Active Channels (#{channels_list.size})")
          channels_list.each { |ch| puts "  #{ch}" }

          phases = data[:phase_list] || []
          return if phases.empty?

          out.spacer
          out.header("Wired Phases (#{phases.size})")
          puts "  #{phases.join(', ')}"
        end
      end
    end
  end
end
