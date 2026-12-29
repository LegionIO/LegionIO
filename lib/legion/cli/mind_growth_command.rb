# frozen_string_literal: true

require 'legion/cli/connection'
require 'legion/cli/output'
require 'legion/extensions/enabled_path'
require 'legion/json'
require 'legion/mode'
require 'legion/readiness'
require 'legion/settings'
require 'legion/settings/resolver'
require 'thor'
require 'uri'

module Legion
  module CLI
    class MindGrowth < Thor
      include Legion::Logging::Helper

      def self.exit_on_failure?
        true
      end

      class_option :json,     type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color, type: :boolean, default: false, desc: 'Disable color output'
      class_option :verbose,  type: :boolean, default: false, aliases: ['-V'], desc: 'Verbose logging'

      desc 'status', 'Inspect growth and the last local canary assessment without starting work'
      option :config_dir, type: :string, desc: 'Config directory path'
      def status(**)
        restriction = prepare_growth_settings
        unavailable = prepare_status unless restriction
        result = if restriction
                   { success: false, error: restriction }
                 elsif unavailable
                   { success: false, canary: { success: false, status: :held, reason: unavailable, generated: false, verified: false, activated: false } }
                 else
                   read_growth_status
                 end
        out = formatter
        return out.json(result) if out.json_mode

        out.header('Mind-Growth Status')
        out.spacer
        canary = result[:canary]
        summary = canary ? result.except(:success, :canary) : result
        if summary[:model_coverage] == []
          out.info('Capability inventory unavailable in this process.')
          summary = summary.except(:coverage, :model_coverage)
        end
        out.detail(summary)
        return unless canary

        # The client's success flag describes the read. Only Eval can assign a verdict.
        out.spacer
        out.header('Local canary')
        out.detail(canary.slice(:case_id, :candidate_id, :original_candidate_id, :revision_candidate_id, :decision_id, :status, :reason, :attempt_reason,
                                :assessment_status, :assessment_reason, :failed_checks, :effect, :measurement_effect, :resolved_checks,
                                :unresolved_checks, :regressed_checks,
                                :revision_status, :diagnostic_status, :correction_status, :region, :artifact, :generated, :verified, :activated))
        decision = canary[:decision]
        if decision
          out.detail(decision.slice(:comparison, :strategy, :location))
          practice = decision[:practice]
          out.detail(practice.slice(:target, :focus, :attempts, :failures, :cases, :history_id)) if practice
        end
        out.info(canary[:technical_question][:question]) if canary[:technical_question]
      end

      desc 'propose', 'Propose a new cognitive concept'
      option :config_dir,  type: :string, desc: 'Config directory path'
      option :category,    type: :string, desc: 'Cognitive category'
      option :description, type: :string, desc: 'Concept description'
      option :name,        type: :string, desc: 'Concept name'
      def propose
        result = with_proposals do
          mind_growth_client.propose_concept(category: options[:category]&.to_sym, description: options[:description], name: options[:name])
        end
        out = formatter
        if out.json_mode
          out.json(result)
        elsif result[:success]
          out.success("Proposal created: #{result.dig(:proposal, :id)}")
        else
          out.warn("Proposal failed: #{result[:error]}")
        end
      end

      desc 'approve ID', 'Record an owner decision without evaluating or building the proposal'
      option :config_dir, type: :string, desc: 'Config directory path'
      def approve(proposal_id)
        result = with_proposals { mind_growth_client.approve_proposal(proposal_id: proposal_id) }
        show_owner_review(result: result)
      end

      desc 'reject ID', 'Reject a proposal'
      map 'reject' => :reject_proposal
      option :config_dir, type: :string, desc: 'Config directory path'
      option :reason, type: :string, desc: 'Rejection reason'
      def reject_proposal(proposal_id)
        result = with_proposals { mind_growth_client.reject_proposal(proposal_id: proposal_id, reason: options[:reason]) }
        show_owner_review(result: result)
      end

      desc 'build ID', 'Build an approved proposal using the local project verifier'
      option :config_dir, type: :string, desc: 'Config directory path'
      def build(proposal_id)
        result = with_proposals do
          client = mind_growth_client
          next { success: false, error: :verified_build_unavailable } unless client.respond_to?(:build_approved_extension)

          missing = load_growth_component(name: :exec, loaded: defined?(Legion::Extensions::Exec::Runners::Bundler))
          missing ||= load_growth_component(name: :codegen, loaded: defined?(Legion::Extensions::Codegen::Client))
          next { success: false, error: missing } if missing

          client.build_approved_extension(proposal_id: proposal_id)
        end
        out = formatter
        return out.json(result) if out.json_mode

        if result[:success]
          state = result.dig(:proposal, :status).to_s == 'passing' ? 'passed' : 'started'
          out.success("Build pipeline #{state} for #{proposal_id[0, 8]}")
          out.detail(result[:pipeline]) if result[:pipeline]
        else
          failure = result.dig(:pipeline, :errors, -1) || {}
          error = result[:error] || failure[:reason] || result[:reason] || failure[:stage]
          out.warn(error ? "Build failed: #{error}" : 'Build failed')
        end
      end

      desc 'proposals', 'List proposals'
      option :config_dir, type: :string, desc: 'Config directory path'
      option :status, type: :string, desc: 'Filter by status'
      option :limit,  type: :numeric, default: 20, desc: 'Max results'
      def proposals
        result = with_proposals { mind_growth_client.list_proposals(status: options[:status]&.to_sym, limit: options[:limit]) }
        show_proposals(result: result)
      end

      desc 'profile', 'Show cognitive architecture profile'
      option :config_dir, type: :string, desc: 'Config directory path'
      def profile(**)
        result = with_growth_catalog(component: 'helpers/constants') { mind_growth_client.cognitive_profile }
        out = formatter
        return out.json(result) if out.json_mode
        return out.warn(result[:error].to_s.tr('_', ' ').capitalize) if result[:error]

        out.header('Cognitive Architecture Profile')
        return out.warn('No capability catalog is available to this process') if result[:inventory_source].to_s == 'unavailable'

        out.spacer
        out.detail(result.slice(:inventory_source, :total_extensions, :overall_coverage))
        coverage = result[:model_coverage]
        # Older analyzers keyed the rows by model. Current reports include the name in each row.
        models = coverage.is_a?(Hash) ? coverage.map { |name, row| row.merge(model: name) } : Array(coverage)
        return if models.empty?

        columns = %i[model coverage missing]
        columns << :unverified if models.any? { |row| row.key?(:unverified) }
        rows = models.map do |row|
          row.values_at(*columns).map { |value| value.is_a?(Array) ? value.join(', ') : value }
        end
        out.spacer
        out.table(columns.map(&:to_s), rows)
      end

      desc 'health', 'Score observed extensions in the registry available to this process'
      option :config_dir, type: :string, desc: 'Config directory path'
      def health(**)
        result = with_growth_catalog(component: 'runners/registry') { registry_fitness }
        out = formatter
        return out.json(result) if out.json_mode
        return out.warn(result[:error].to_s.tr('_', ' ').capitalize) if result[:error]

        out.header('Extension Fitness')
        return out.warn('No active extensions in the registry available to this process') if result[:reason] == :empty_registry
        return out.warn('No usable activity measurements in the registry available to this process') if result[:ranked].empty?

        out.info('Invocations show activity visible to this process. Fitness can include initial health values and configured defaults.')
        rows = result[:ranked].map do |entry|
          score = entry[:fitness]
          fitness = score.is_a?(Numeric) && score.real? && score.finite? ? format('%.3f', score) : 'unmeasured'
          [entry[:name], entry[:invocation_count] || 'unreported', fitness]
        end
        out.table(%w[extension invocations fitness], rows)
      end

      desc 'report', 'Generate retrospective report'
      option :config_dir, type: :string, desc: 'Config directory path'
      def report
        result = with_proposals { mind_growth_client.session_report }
        out = formatter
        if out.json_mode
          out.json(result)
        else
          out.header('Mind-Growth Report')
          out.spacer
          out.detail(result)
        end
      end

      desc 'wire ID', 'Check a passing proposal against the tick phase registered in this process'
      option :config_dir, type: :string, desc: 'Config directory path'
      option :phase, type: :string, desc: 'Requested phase must match the registered extension'
      def wire(proposal_id)
        result = with_proposals do
          runner = Legion::Extensions::MindGrowth::Runners::Orchestrator
          expected = options[:phase]
          if expected && !runner.method(:post_build_pipeline).parameters.include?(%i[key expected_phase])
            next { success: false, activated: false, skipped: true, reason: :phase_check_unavailable }
          end

          runner.post_build_pipeline(**{ proposal_id: proposal_id, expected_phase: expected }.compact)
        end
        return formatter.json(result) if formatter.json_mode

        if result[:skipped]
          say_status :skipped, result[:reason], :yellow
        elsif result[:activated]
          say_status :activated, "#{proposal_id} activated in this process", :green
        elsif result[:error]
          say_status :error, result[:error], :red
        else
          say_status :partial, result[:reason] || "Wire: #{result[:wire]}, Test: #{result[:integration_test]}", :yellow
        end
      rescue StandardError => e
        handle_exception(e, level: :error, operation: :mind_growth_wire)
        return formatter.json({ success: false, activated: false, error: e.message }) if formatter.json_mode

        say_status :error, e.message, :red
      end

      desc 'history', 'Show recent proposal history'
      option :config_dir, type: :string, desc: 'Config directory path'
      option :limit, type: :numeric, default: 50, desc: 'Max results'
      def history
        result = with_proposals { mind_growth_client.list_proposals(limit: options[:limit]) }
        show_proposals(result: result)
      end

      private

      # A missing optional catalog must not hide saved proposals or assessments.
      def read_growth_status(**)
        unavailable = load_growth_catalog(component: 'helpers/constants')
        report = with_proposal_cache { mind_growth_client.growth_status }
        if report[:error] == :cache_unavailable
          # A local receipt is independent of the proposal store. Do not
          # present an empty in-process cache as the shared proposal count.
          report = mind_growth_client.growth_status.merge(proposals: nil, proposal_cache: :unavailable)
        end
        return report unless unavailable && report[:model_coverage]&.any?

        # An already loaded Self must still honor a later opt-out. Match Growth's empty inventory.
        report.merge(coverage: 0.0, model_coverage: [])
      end

      def with_growth_catalog(component:, **)
        restriction = prepare_growth_settings || load_growth_catalog(component: component)
        return { success: false, error: restriction } if restriction

        require_mind_growth!
        yield
      end

      def load_growth_catalog(component:, **)
        extensions = Legion::Settings[:extensions]
        return :agentic_self_blocked if Array(extensions[:blocked]).include?('lex-agentic-self')

        return :agentic_self_disabled unless Legion::Extensions.enabled_path?(settings_path: %i[agentic self metacognition])

        path = "legion/extensions/agentic/self/metacognition/#{component}"
        require path
        nil
      rescue LoadError => e
        raise unless path && e.path == path

        handle_exception(e, level: :warn, operation: :mind_growth_catalog)
        :catalog_unavailable
      end

      # Self can read an existing Data connection or its own process-local registry.
      # Names from the capability catalog and initial registration scores are not observations.
      def registry_fitness(**)
        report = Legion::Extensions::Agentic::Self::Metacognition::Runners::Registry.list_extensions(status: 'active')
        return { success: false, error: :registry_unavailable } unless report in { success: true, extensions: Array => entries }

        observations = entries.filter_map do |row|
          next unless row in { name: String => name, invocation_count: Integer => count, health_score: Numeric }
          next if name.strip.empty? || !count.positive?
          next unless row.values_at(:health_score, :impact_score, :error_rate).compact.all? { |n| n.is_a?(Numeric) && n.real? && n.between?(0, 1) }

          latency = row[:avg_latency_ms]
          next unless latency.nil? || (latency.is_a?(Numeric) && latency.real? && latency.finite? && !latency.negative?)

          row.slice(:name, :invocation_count, :health_score, :impact_score, :error_rate, :avg_latency_ms)
        end
        return mind_growth_client.validate_fitness(extensions: observations) if observations.any?

        { success: true, ranked: [], prune_candidates: 0, improvement_candidates: 0, measured: false,
          reason: entries.empty? ? :empty_registry : :no_observations }
      end

      def show_proposals(result:, **)
        out = formatter
        return out.json(result) if out.json_mode
        return out.warn('Proposal cache unavailable') if result[:error] == :cache_unavailable
        return out.warn(result[:error].to_s.tr('_', ' ').capitalize) if result[:error]

        columns = %i[id name category status manual_decision score_source created_at]
        rows = Array(result[:proposals]).map { |proposal| proposal.values_at(*columns) }
        return out.warn('No proposals found') if rows.empty?

        out.table(columns.map(&:to_s), rows)
      end

      def show_owner_review(result:, **)
        out = formatter
        unless result[:success]
          return out.json(result) if out.json_mode

          return out.warn("Proposal #{result[:error].to_s.tr('_', ' ')}")
        end

        # Older companions confirm only the in-process decision. A cache
        # acknowledgement and a passing evaluation are independent evidence.
        cache = result[:cache_saved] == true ? :acknowledged : :unconfirmed
        report = result.merge(manual_decision: result.fetch(:manual_decision, result[:status]),
                              evaluation_status: evaluation_status(result: result), cache_status: cache)
        return out.json(report) if out.json_mode

        out.header('Owner review')
        out.detail(report.slice(:proposal_id, :manual_decision, :score_source, :evaluation_status, :cache_status, :reason))
      end

      def evaluation_status(result:, **)
        return :unmeasured unless %i[supplied model].include?(result[:score_source])
        return :unmeasured unless [true, false].include?(result[:passing_evaluation])

        result[:passing_evaluation] ? :passed : :failed
      end

      def formatter
        @formatter ||= Output::Formatter.new(
          json:  options[:json] || parent_options&.[](:json),
          color: !(options[:no_color] || parent_options&.[](:no_color))
        )
      end

      def with_proposals(**, &)
        restriction = prepare_growth_settings
        return { success: false, error: restriction } if restriction

        require_mind_growth!
        with_proposal_cache(&)
      end

      # Mind Growth reads the cache once, when it creates the proposal store.
      # Restrict this CLI session to configured endpoints on both cache tiers.
      def with_proposal_cache(**)
        return yield if Legion::Mode.lite?

        cache = Legion::Settings[:cache]
        shared = configured_cache?(config: cache)
        local = cache.is_a?(Hash) && cache[:failback_to_local] != false && configured_cache?(config: Legion::Settings[:cache_local])
        return yield unless shared || local

        Legion::CLI::Connection.ensure_cache
        return yield if Legion::Cache.connected?
        return { success: false, error: :cache_unavailable } if shared && unresolved_cache_identity?(config: cache)
        return { success: false, error: :cache_unavailable } if local && unresolved_cache_identity?(config: Legion::Settings[:cache_local])

        opened = true
        Legion::Settings.with_overlay(cache: { enabled: shared, reconnect: { enabled: false } }, cache_local: { enabled: local }) do
          return { success: false, error: :cache_unavailable } unless Legion::Cache.setup && Legion::Cache.connected?

          yield
        end
      ensure
        Legion::Cache.shutdown if opened
      end

      # This CLI intentionally does not acquire leases. Never send a config
      # reference to a backend in place of the credential it represents.
      def unresolved_cache_identity?(config:)
        config.values_at(:username, :password).flatten.any? do |value|
          value.is_a?(String) && Legion::Settings::Resolver::URI_PATTERN.match?(value)
        end
      end

      def configured_cache?(config:, **)
        return false unless config.is_a?(Hash) && config[:enabled] != false

        nodes = Array(config[:servers]) + Array(config[:server])
        cluster = Array(config[:cluster])
        nodes = cluster if config[:driver].to_s == 'redis' && cluster.any?
        nodes.any? && nodes.all? do |node|
          address = node.is_a?(Hash) ? node[:host] : node
          next false unless address.is_a?(String) && !address.strip.empty?

          # Hostless Redis URLs and bare ports can imply a default server.
          host = address.include?('://') ? ::URI.parse(address).host.to_s : address.strip
          !host.empty? && !host.match?(/\A:\d*\z/)
        end
      rescue ::URI::InvalidURIError
        raise Legion::CLI::Error, 'Invalid cache endpoint', cause: nil
      end

      def prepare_growth_settings(**)
        return :settings_reloading if Legion::Readiness.status[:settings] == false

        if Legion::Logging.current_settings.empty?
          Legion::CLI::Connection.ensure_logging
          Legion::Logging.log.reopen($stderr)
        end
        directory = options[:config_dir] || parent_options&.[](:config_dir)
        if directory && (directory.strip.empty? || !Dir.exist?(File.expand_path(directory)))
          raise Legion::CLI::Error, 'The selected config directory does not exist'
        end

        if directory && (Legion::CLI::Connection.settings? || Legion::Settings.loaded?)
          active = Legion::CLI::Connection.config_dir
          unless active && File.identical?(File.expand_path(active), File.expand_path(directory))
            raise Legion::CLI::Error, 'Settings are already loaded. Read the selected directory in a fresh CLI process.'
          end
        elsif directory
          Legion::CLI::Connection.config_dir = File.expand_path(directory)
        end
        Legion::CLI::Connection.ensure_settings(resolve_secrets: false)
        growth_restriction(name: :mind_growth)
      end

      def prepare_status(**)
        scope = Legion::Settings.dig(:extensions, :mind_growth, :canary)
        if scope.is_a?(Hash) && scope[:comparison]
          missing = load_growth_component(name: :eval, loaded: defined?(Legion::Extensions::Eval::Client))
          return missing if missing
        end

        require_mind_growth!
        return if scope.nil?

        load_growth_component(name: :codegen, loaded: defined?(Legion::Extensions::Codegen::Client))
      end

      def growth_restriction(name:, **)
        return :"#{name}_disabled" unless Legion::Extensions.enabled_path?(settings_path: [name])

        :"#{name}_blocked" if Array(Legion::Settings[:extensions][:blocked]).include?("lex-#{name.to_s.tr('_', '-')}")
      end

      # These dependencies are optional for standalone installations.
      # A missing transitive dependency is an error in that LEX.
      def load_growth_component(name:, loaded:, **)
        restriction = growth_restriction(name: name)
        return restriction if restriction
        return if loaded

        require 'legion/extensions/definitions' if name == :exec
        require "legion/extensions/#{name}"
        nil
      rescue LoadError => e
        raise unless e.path == "legion/extensions/#{name}"

        handle_exception(e, level: :warn, operation: :mind_growth_component)
        :"#{name}_unavailable"
      end

      def require_mind_growth!(**)
        require 'legion/extensions/mind_growth' unless defined?(Legion::Extensions::MindGrowth::Client)
      rescue LoadError => e
        raise unless e.path == 'legion/extensions/mind_growth'

        raise Legion::CLI::Error, 'lex-mind-growth extension is not loaded. Install and enable it first.'
      end

      def mind_growth_client
        @mind_growth_client ||= Legion::Extensions::MindGrowth::Client.new
      end
    end
  end
end
