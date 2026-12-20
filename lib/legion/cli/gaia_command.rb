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

module Legion
  module CLI
    class Gaia < Thor
      include Legion::Logging::Helper

      OUTCOMES = %w[helpful unhelpful cancelled resolved abandoned disconfirmed kept forgotten retry].freeze
      REFERENCE = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/
      CONCEPT_ID = /\A[0-9a-f]{64}\z/
      REPLACEMENT_BYTES = 320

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
      class_option :identity_token_file, type: :string, desc: 'Owner-only file with a Legion human JWT'

      desc 'mind', 'Show your GAIA goals, evidence and preparations'
      def mind(**)
        owner_action do
          data = owner_request(path: '/api/gaia/mind')
          json_output? ? formatter.json(data) : show_mind(data: data)
        end
      end

      # Thor invokes command methods with positional arguments from ARGV.
      # These adapters pass named values into the owner operations.
      desc 'goal GOAL_ID', 'Inspect a goal and any verified work GAIA prepared'
      def goal(goal_id, **)
        inspect_goal(goal_id: goal_id)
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

        if json_output?
          out.json(data)
          return
        end

        out.header('GAIA Sensory Buffer')
        out.detail({
                     'Depth'    => (data[:depth] || 0).to_s,
                     'Empty'    => (data[:empty] || true).to_s,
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

        private

        def inspect_goal(goal_id:, **)
          owner_action do
            validate_reference!(id: goal_id)
            data = owner_request(path: "/api/gaia/goals/#{goal_id}")
            item = owner_item(data: data, key: :goal, id: goal_id)
            item = item.except(:artifact) unless verified_work?(item: item)
            json_output? ? formatter.json(item) : show_goal(item: item)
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

        def owner_request(path:, payload: nil, delete: false, **)
          host = options[:host]
          host = '127.0.0.1' if host == 'localhost'
          raise Legion::CLI::Error, 'Use --tls for remote GAIA credentials' unless options[:tls] || %w[127.0.0.1 ::1].include?(host)

          # Owner requests never follow redirects or inherit an HTTP proxy.
          http = Net::HTTP.new(host, options[:port], nil)
          http.use_ssl = options[:tls]
          http.open_timeout = 3
          http.read_timeout = 10
          request = if delete
                      Net::HTTP::Delete.new(path)
                    elsif payload
                      Net::HTTP::Post.new(path)
                    else
                      Net::HTTP::Get.new(path)
                    end
          if options[:identity_token_file]
            token = Legion::CLI::Connection.identity_token(path: options[:identity_token_file])
            request['Authorization'] = "Bearer #{token}"
          end
          request['Content-Type'] = 'application/json'
          yield if block_given?
          request.body = Legion::JSON.dump(payload) if payload
          response = http.request(request)
          raise Legion::CLI::Error, 'GAIA requires an authenticated human' if response.code == '401'
          raise Legion::CLI::Error, 'GAIA access denied. Check the permissions for this route.' if response.code == '403'
          raise Legion::CLI::Error, 'GAIA could not find this item for you' if response.code == '404'

          if response.code == '409'
            raise Legion::CLI::Error, 'Feedback was not recorded. Check the item and evidence ID.' if payload

            raise Legion::CLI::Error, 'No GAIA profile is available for this person.'
          end
          raise Legion::CLI::Error, "GAIA request failed (HTTP #{response.code})" unless response.code == '200'

          parsed = Legion::JSON.load(response.body)
          raise Legion::CLI::Error, 'Unexpected GAIA response' unless parsed.is_a?(Hash) && parsed[:data].is_a?(Hash)

          parsed[:data]
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError, SocketError
          raise Legion::CLI::Error, 'Could not reach the configured GAIA API', cause: nil
        rescue Legion::JSON::ParseError
          raise Legion::CLI::Error, 'Invalid GAIA response', cause: nil
        end

        def show_mind(data:, **)
          candidates = [data[:selected_pursuit], data[:selected_goal]].compact
          goals = Array(data[:goals]) + Array(data[:pursuits])
          held_ids = (goals + candidates).filter_map { |item| item[:id] if paused?(item: item) }
          selected = candidates.find { |item| !held_ids.include?(item[:id]) }
          formatter.header('GAIA partner report')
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

            formatter.info(terminal_text(value: "#{goal[:id]} [#{goal[:status]}] #{goal[:content]}"))
          end
          Array(data[:preparations]).each do |item|
            next if held_ids.include?(item[:goal_id])

            formatter.info(terminal_text(value: "Prepared for #{item[:goal_id]} — #{item[:first_check]}"))
          end
          Array(data[:pursuits]).each do |item|
            next show_hold(item: item, kind: :goal) if held_ids.include?(item[:id])

            label = item[:objective] || item[:topic]
            availability = verified_work?(item: item) ? ' · work ready for review' : ''
            formatter.info(terminal_text(value: "#{item[:id]} [#{item[:status]} · #{item[:stage]}] #{label}#{availability}"))
          end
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

        def show_goal(item:, **)
          formatter.header('GAIA goal')
          fields = {
            'ID'          => terminal_text(value: item[:id]),
            'Status'      => terminal_text(value: item[:status]),
            'Stage'       => terminal_text(value: item[:stage]),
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
          if item[:status] == 'blocked' && item[:origin] == 'self' && !paused?(item: item)
            formatter.info('Work stopped before it passed review. To try again, use legion gaia feedback GOAL_ID retry.')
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

        # The report may contain arbitrary text in any language. Never send
        # agent-proposed ANSI control sequences or bidi overrides to the shell.
        def terminal_text(value:, multiline: false, **)
          value.to_s.gsub(/[[:cntrl:]\u202a-\u202e\u2066-\u2069]/) { |ch| multiline && ch == "\n" ? ch : ' ' }
        end

        def api_get(path)
          return owner_request(path: path) if options[:identity_token_file]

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
