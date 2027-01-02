# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'sequel'

module Legion
  module Workflow
    # Each repository has its own schedule. Synapse measures deliveries
    # through a single registered GitHub-to-Eval relationship.
    class GithubEval
      include Legion::Logging::Helper

      class Conflict < StandardError; end

      NAME = 'github.technical.eval'
      TYPE = 'technical_canary'
      SOURCE = 'Legion::Extensions::Github::Runners::TechnicalEvents'
      TARGET = 'Legion::Extensions::Eval::Canary::Runners::Technical'

      def initialize(mode:, dry_run: false, limit: nil, **)
        raise ArgumentError, 'Invalid GitHub evaluation operation' unless %i[status history enable disable].include?(mode)
        raise Conflict, 'Use --limit only with --history' if !limit.nil? && mode != :history
        raise Conflict, '--limit must be a positive integer' unless limit.nil? || (limit.is_a?(Integer) && limit.positive?)

        @mode = mode
        @limit = limit
        @dry_run = dry_run
        @write = !dry_run && %i[enable disable].include?(mode)
      end

      def call(**)
        dependencies
        @tenant = Legion::Settings.dig(:data, :tenant_id)
        raise Conflict, 'Use a nonempty data.tenant_id or leave it unset' unless @tenant.nil? || (@tenant.is_a?(String) && !@tenant.strip.empty?)

        configure_feed if @mode == :enable
        db = Legion::Data::Model::Relationship.db
        unless @schedules.db.equal?(db) && (!@client || Legion::Extensions::Synapse::Data::Model::Synapse.db.equal?(db))
          raise Conflict, 'Schedules, relationships and Synapse must use the same database'
        end

        options = @write && db.database_type == :sqlite ? { mode: :immediate } : {}
        options = { isolation: :repeatable, read_only: true } if !@write && db.database_type == :postgres
        db.transaction(**options) do
          resolve_endpoints
          reconcile
        end
      end

      private

      def activate_dependency(name:, requirement:, **)
        gem name, requirement
      rescue Gem::LoadError => e
        # RubyGems can omit the requirement when an older version is already active.
        # A failure in a transitive dependency belongs to that gem.
        e.requirement ||= Gem::Requirement.new(requirement) if e.name == name
        raise
      end

      def dependencies
        activate_dependency(name: 'lex-scheduler', requirement: @mode == :enable ? '>= 0.4.9' : '>= 0.4.2')
        require 'legion/extensions/scheduler/data/models/schedule'
        require 'legion/extensions/scheduler/data/models/schedule_occurrence'
        @schedules = Legion::Extensions::Scheduler::Data::Model::Schedule
        return if @mode == :disable

        activate_dependency(name: 'lex-synapse', requirement: '>= 0.4.58')
        require 'legion/extensions/synapse/client'
        @client = Legion::Extensions::Synapse::Client.new
        return unless @mode == :enable

        activate_dependency(name: 'lex-tasker', requirement: '>= 0.4.3')
        activate_dependency(name: 'lex-eval', requirement: '>= 0.3.16')
        activate_dependency(name: 'lex-github', requirement: '>= 0.3.21')
        require 'legion/extensions/github/settings'
        require 'legion/extensions/github/data/models/github_technical_feed'
        verify_migrations
      rescue Gem::LoadError => e
        raise Conflict, "Install the required workflow dependency #{e.name} #{e.requirement}"
      end

      def verify_migrations
        required = {
          @schedules                                                     => %i[context lock_version definition_version interval_basis overlap_policy
                                                                               misfire_policy],
          Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence => %i[schedule_id task_id occurrence_key completed_at],
          Legion::Extensions::Github::Data::Model::GithubTechnicalFeed   => %i[tenant_id repository checkpoint pending_task_id pending generation],
          Legion::Extensions::Synapse::Data::Model::SynapseSignal        => %i[task_id target_runner_class target_function evaluation_key evaluation_result],
          Legion::Data::Model::Task                                      => %i[tenant_id function_args results idempotency_key task_delay]
        }
        required.each do |model, fields|
          next if model.db.equal?(@schedules.db) && (fields - model.columns).empty?

          raise Conflict, "Check #{model.table_name} migrations on the shared schedule database before enabling"
        end
      end

      def configure_feed
        config = Legion::Settings[:extensions]
        %i[github eval scheduler tasker synapse].each do |extension|
          raise Conflict, "Enable extensions.#{extension} before installing this workflow" if config.dig(extension, :enabled) == false
        end
        policy = Legion::Extensions::Github.default_settings.fetch(:technical_events)
        custom = config.dig(:github, :technical_events)
        raise Conflict, 'extensions.github.technical_events must be an object' unless custom.nil? || custom.is_a?(Hash)

        policy = policy.merge(custom) if custom
        unless policy[:enabled] == true && config.dig(:eval, :canary, :enabled) == true
          raise Conflict, 'Enable extensions.github.technical_events and extensions.eval.canary before installing this workflow'
        end

        @interval = policy[:interval_seconds]
        raise Conflict, 'The GitHub poll interval must be a positive integer' unless @interval.is_a?(Integer) && @interval.positive?

        @overlap = configured_overlap(policy: policy)
        @repositories = begin
          Legion::Extensions::Github.technical_repositories(policy: policy)
        rescue ArgumentError => e
          raise Conflict, e.message
        end
        raise Conflict, 'Configure at least one repository before enabling this workflow' if @repositories.empty?
      end

      def configured_overlap(policy:)
        # GitHub 0.3.10 predates the option and supports only the original policy.
        return 'forbid' if !policy.key?(:overlap_policy) && Gem.loaded_specs.fetch('lex-github').version < Gem::Version.new('0.3.11')

        selected = policy[:overlap_policy]
        return selected if selected == 'forbid'
        raise Conflict, 'extensions.github.technical_events.overlap_policy must be forbid or allow_one_stale' unless selected == 'allow_one_stale'

        activate_dependency(name: 'lex-github', requirement: '>= 0.3.11')
        activate_dependency(name: 'lex-scheduler', requirement: '>= 0.4.3')
        selected
      rescue Gem::LoadError => e
        raise Conflict, "Install #{e.name} #{e.requirement} for allow_one_stale"
      end

      def locked(query)
        @write ? query.for_update : query
      end

      def resolve_endpoints
        @source = function_id(extension: 'github', namespace: SOURCE, function: 'collect', prefix: 'lex.github.runners.technical_events')
        @target = function_id(extension: 'eval_canary', namespace: TARGET, function: 'evaluate_change', prefix: 'lex.eval.canary.runners.technical')
        return unless @mode == :enable

        function_id(extension: 'tasker', namespace: 'Legion::Extensions::Tasker::Runners::CheckSubtask', function: 'check_subtasks')
        function_id(extension: 'scheduler', namespace: 'Legion::Extensions::Scheduler::Runners::Schedule', function: 'schedule_tasks')
      end

      def function_id(extension:, namespace:, function:, prefix: nil)
        label = "#{namespace}##{function}"
        runners = locked(Legion::Data::Model::Runner.where(namespace: namespace)).limit(2).all
        raise Conflict, "Expected one registered runner for #{label}" unless runners.one?

        runner = runners.first
        owner = runner.extension
        unless owner && owner[:name] == extension && owner[:namespace] == namespace.partition('::Runners::').first
          raise Conflict, "Unexpected extension for #{label}"
        end

        functions = locked(runner.functions_dataset.where(name: function)).limit(2).all
        raise Conflict, "Expected one registered function for #{label}" unless functions.one?

        entry = functions.first
        records = [owner, runner, entry]
        raise Conflict, "Different tenant for #{label}" if records.any? { |record| record[:tenant_id] && record[:tenant_id] != @tenant }
        return entry.id if @mode == :disable

        raise Conflict, "Inactive registration for #{label}" unless records.all? { |record| record[:active] }
        if prefix && (!entry[:remote_invocable] || runner[:routing_key] != prefix || owner[:exchange] != prefix.partition('.runners.').first)
          raise Conflict, "Expected a registered subscription for #{label}"
        end

        entry.id
      end

      def link_attributes
        { name: NAME, relationship_type: TYPE, trigger_id: @source, action_id: @target, allow_new_chains: true, delay: 0,
          chain_id: nil, conditions: nil, transformation: nil, engine: nil, options: nil, debug: false }
      end

      def existing_link
        links = Legion::Data::Model::Relationship.where(name: NAME).or(trigger_id: @source, action_id: @target)
        rows = locked(links).limit(2).all
        return if rows.empty?

        unless rows.one? && link_attributes.all? { |field, value| rows.first[field] == value } &&
               rows.first[:status] == (rows.first[:active] ? 'active' : 'inactive')
          raise Conflict, 'A different or duplicate relationship already owns the GitHub evaluation name or endpoints'
        end

        rows.first
      end

      def schedule_attributes(repository:, overlap:)
        {
          name: "#{NAME}/#{repository}", function_id: @source, cron: nil, transformation: nil, task_ttl: nil,
          interval_basis: 'scheduled', overlap_policy: overlap, misfire_policy: 'coalesce',
          payload: Legion::JSON.dump({ repository: repository }), context: Legion::JSON.dump({ tenant_id: @tenant }.compact)
        }
      end

      def existing_schedules
        query = @schedules.where(function_id: @source).or(Sequel.like(:name, "#{NAME}/%"))
        locked(query).order(:id).each_with_object({}) do |row, index|
          repository = row[:name].delete_prefix("#{NAME}/")
          expected = schedule_attributes(repository: repository, overlap: row[:overlap_policy])
          unless !index.key?(repository) && %w[forbid allow_one_stale].include?(row[:overlap_policy]) && expected.all? { |key, value| row[key] == value }
            raise Conflict, "Conflicting or duplicate GitHub evaluation schedule #{row.id}"
          end

          index[repository] = row
        end
      end

      def reconcile
        link = existing_link
        rows = existing_schedules
        raise Conflict, 'Managed schedules exist without the expected relationship' if !link && rows.any?

        route = @client.relationship_status(relationship_id: link.id, include_disabled: true) if @client && link
        raise Conflict, "Cannot verify Synapse enrollment (#{route[:reason]})" if route && !route[:success]

        action = link_action(link: link, route: route)
        if @write && action == :disable
          link.update(active: false, status: 'inactive')
        elsif @write && action != :unchanged
          link ||= Legion::Data::Model::Relationship.create(**link_attributes, active: true, status: 'active')
          link.update(active: true, status: 'active', updated: Sequel::CURRENT_TIMESTAMP) unless link[:active]
          route = @client.enroll_relationship(relationship_id: link.id)
          unless route[:success] && route[:enrolled] && route[:relationship_id] == link.id && route[:synapse_id].is_a?(Integer)
            raise Conflict, 'Could not enroll the GitHub evaluation relationship'
          end
        end
        schedules = (@repositories.to_a | rows.keys).sort.map do |repo|
          reconcile_schedule(repository: repo, row: rows[repo], relationship: link, route: route)
        end
        changes = action != :unchanged || schedules.any? { |item| item[:action] != :unchanged }
        result = {
          success: true, name: NAME, action: action, changed: @write && changes, dry_run: @dry_run,
          status: status(link: link, route: route, schedules: schedules), relationship_id: link&.id, synapse_id: route&.dig(:synapse_id),
          trigger_id: @source, action_id: @target, schedules: schedules
        }
        result[:issue_reviews] = issue_reviews(result: result) if @mode == :history
        result
      end

      # Synapse 0.4.44 supports the delivery ledger. Reference predictions
      # require its optional 0.4.45 reader and the configured tenant.
      def issue_reviews(result:)
        return { available: false, reason: :not_enabled, reviews: [] } unless result[:status] == :enabled
        return { available: false, reason: :issue_reviews_unavailable, reviews: [] } unless @client.respond_to?(:issue_reviews)

        Legion::Data.load_models unless Legion::Settings[:data][:models][:loaded]
        report = Legion::Settings.with_overlay(data: { connected: Legion::Data.connection.test_connection }) do
          @client.issue_reviews(tenant_id: @tenant, limit: @limit)
        end
        return { available: false, reason: report[:reason], reviews: [] } unless report[:success] && report[:reviews].is_a?(Array)

        repositories = result[:schedules].select { |row| row[:active] }.map { |row| row[:repository] }
        reviews = report[:reviews].filter_map do |row|
          next unless row[:relationship_id] == result[:relationship_id] && row[:synapse_id] == result[:synapse_id]
          next unless repositories.include?(row[:repository])

          row.slice(:repository, :issue_number, :change_number, :basis, :status, :eligible_reference, :backfill, :prediction,
                    :source_task_id, :source_signal_id, :task_id, :signal_id, :proposal_id, :challenge_id, :challenge_outcome)
        end
        { available: true, reviews: reviews }
      end

      def link_action(link:, route:)
        return :unchanged if %i[status history].include?(@mode)
        return link && link[:active] ? :disable : :unchanged if @mode == :disable
        return :create unless link
        return :enable unless link[:active]

        route[:enrolled] ? :unchanged : :enroll
      end

      def status(link:, route:, schedules:)
        return :absent unless link
        return :disabled unless link[:active]
        return :unenrolled if route && !route[:enrolled]

        schedules.any? { |entry| entry[:active] } ? :enabled : :unscheduled
      end

      def schedule_action(repository:, row:)
        return :unchanged if %i[status history].include?(@mode)
        return row[:active] ? :disable : :unchanged unless @repositories.to_a.include?(repository)
        return :create unless row
        return :enable unless row[:active]

        row[:interval] == @interval && row[:overlap_policy] == @overlap ? :unchanged : :reschedule
      end

      def reconcile_schedule(repository:, row:, relationship:, route:)
        action = schedule_action(repository: repository, row: row)
        if @write && action == :create
          row = @schedules.create(**schedule_attributes(repository: repository, overlap: @overlap), active: true, interval: @interval)
        elsif @write && action != :unchanged
          attributes = { active: action != :disable, lock_version: row[:lock_version] + 1, updated: Time.now }
          if action != :disable
            attributes[:interval] = @interval if row[:interval] != @interval
            attributes[:overlap_policy] = @overlap
          end
          row.update(attributes)
        end
        result = { repository: repository, schedule_id: row&.id, active: row&.active, interval_seconds: row&.interval,
                   overlap_policy: row&.overlap_policy, action: action }
        result.merge!(planned_interval_seconds: @interval, planned_overlap_policy: @overlap) if @dry_run && %i[create enable reschedule].include?(action)
        result.merge!(history(schedule: row, relationship: relationship, route: route)) if @mode == :history
        result
      end

      # Report the last poll separately from the last evaluation. A quiet
      # poll must not erase the evidence of an earlier independent delivery.
      def history(schedule:, relationship:, route:)
        tasks = Legion::Data::Model::Task.where(tenant_id: @tenant)
        occurrences = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.where(schedule_id: schedule.id)
        parents = tasks.where(function_id: @source, id: occurrences.select(:task_id))
        latest = parents.reverse_order(:id).first
        queued = parents.where(status: 'task.queued').order(:id).limit(2).select_map(:id)
        result = { poll_task_id: latest&.id, poll_status: latest&.status, queued_poll_ids: queued }
        child = tasks.where(parent_id: parents.select(:id), relationship_id: relationship.id, function_id: @target).reverse_order(:id).first
        return result unless child

        signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal.first(task_id: child.id, synapse_id: route[:synapse_id]) if route[:enrolled]
        result.merge(source_task_id: child.parent_id, evaluation_task_id: child.id, evaluation_status: child.status,
                     signal_id: signal&.id, outcome: signal&.downstream_outcome)
      end
    end
  end
end
