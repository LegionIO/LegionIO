# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'sequel'

module Legion
  module Workflow
    # Tick already owns the tracked Executive invocation. Only the ready
    # transition needs a Tasker relationship and an explicit Synapse route.
    class GaiaReview
      include Legion::Logging::Helper

      class Conflict < StandardError; end

      NAME = 'gaia.workflow.review'
      TYPE = 'synapse_review'
      SOURCE = 'Legion::Extensions::Agentic::Executive::Runners::Goals'
      TARGET = 'Legion::Extensions::Synapse::Runners::GaiaReport'
      TASKER = 'Legion::Extensions::Tasker::Runners::CheckSubtask'
      READY = { all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }.freeze].freeze }.freeze
      REVIEW_ROUTES = { 'synapse' => 'synapse.gaia_report', 'lex.synapse' => 'lex.synapse.runners.gaia_report' }.freeze

      def initialize(mode:, dry_run: false, **)
        raise ArgumentError, 'Invalid workflow operation' unless %i[status history enable disable].include?(mode)

        @mode = mode
        @dry_run = dry_run
        @write = !dry_run && %i[enable disable].include?(mode)
      end

      def call(**)
        client = synapse_client
        tenant = configured_tenant
        db = Legion::Data::Model::Relationship.db
        if client && !Legion::Extensions::Synapse::Data::Model::Synapse.db.equal?(db)
          raise Conflict, 'The Synapse route and Tasker relationship must share one database'
        end

        options = @write && db.database_type == :sqlite ? { mode: :immediate } : {}
        options = { isolation: :repeatable, read_only: true } if %i[status history].include?(@mode) && db.database_type == :postgres
        db.transaction(**options) do
          # Serialize installers on the same registered source, even when no
          # relationship exists yet. The relationship name has no unique index.
          source = function_id(extension: 'agentic_executive', namespace: SOURCE, name: 'advance', remote: false, tenant: tenant)
          target = function_id(extension: 'synapse', namespace: TARGET, name: 'review_workflow', remote: true, tenant: tenant)
          function_id(extension: 'tasker', namespace: TASKER, name: 'check_subtasks', tenant: tenant) unless @mode == :disable
          row = existing_relationship(source: source, target: target)
          result = reconcile(source: source, target: target, row: row, client: client)
          if %i[status history].include?(@mode) && result[:status] == :enabled
            result[:eligible_workflow_count] = eligible_workflow_count(tenant: tenant, review_action: target)
          end
          @mode == :history ? history(result: result, client: client, tenant: tenant) : result
        end
      end

      private

      def synapse_client
        # These are optional extensions. A catalog entry identifies a
        # function, but cannot certify the version of a remote worker.
        return if @mode == :disable && Gem::Specification.find_all_by_name('lex-synapse', '>= 0.4.58').empty?

        gem 'lex-tasker', '>= 0.4.2' if @mode == :enable
        gem 'lex-synapse', '>= 0.4.58'
        require 'legion/extensions/synapse/client'
        Legion::Extensions::Synapse::Client.new
      rescue Gem::LoadError
        raise Conflict, 'Install Tasker 0.4.2 and Synapse 0.4.58 or later before enabling GAIA review', cause: nil
      end

      def function_id(extension:, namespace:, name:, tenant:, **options)
        remote = options[:remote]
        functions = Sequel[:functions]
        runners = Sequel[:runners]
        extensions = Sequel[:extensions]
        query = Legion::Data::Model::Function
                .join(:runners, id: functions[:runner_id])
                .join(:extensions, id: runners[:extension_id])
                .where(runners[:namespace] => namespace, functions[:name] => name)
                .select(functions[:id], functions[:active], functions[:remote_invocable], runners[:active].as(:runner_active),
                        functions[:tenant_id], runners[:tenant_id].as(:runner_tenant_id), extensions[:tenant_id].as(:extension_tenant_id),
                        runners[:queue], runners[:routing_key], extensions[:exchange], extensions[:name].as(:extension),
                        extensions[:active].as(:extension_active), extensions[:namespace].as(:extension_namespace))
        matches = locked(query).naked.limit(2).all
        label = "#{namespace}##{name}"
        raise Conflict, "Expected exactly one registered #{label}" unless matches.one?

        function = matches.first
        unless function[:extension] == extension && function[:extension_namespace] == namespace.partition('::Runners::').first
          raise Conflict, "Unexpected extension for #{label}"
        end

        scopes = function.values_at(:tenant_id, :runner_tenant_id, :extension_tenant_id).compact
        raise Conflict, "Different tenant for #{label}" unless scopes.all? { |scope| scope == tenant }

        return function[:id] if @mode == :disable

        raise Conflict, "Inactive registration for #{label}" unless function.values_at(:active, :runner_active, :extension_active).all?
        if !remote.nil? && function[:remote_invocable] != remote
          raise Conflict, "Expected #{label} to be #{remote ? 'remotely callable' : 'local only'}"
        end

        verify_review_route(function: function, label: label) if remote

        function[:id]
      end

      def verify_review_route(function:, label:, **)
        exchange = function[:exchange]
        prefix = function[:routing_key]
        raise Conflict, "Missing transport route for #{label}" if exchange.to_s.strip.empty? || (prefix.to_s.strip.empty? && function[:queue].to_s.strip.empty?)

        # Tasker falls back to exchange.queue only when the registered prefix is blank.
        prefix = "#{exchange}.#{function[:queue]}" if prefix.to_s.strip.empty?
        raise Conflict, "Unexpected Synapse review route for #{label}" unless REVIEW_ROUTES[exchange] == prefix
      end

      def locked(query)
        @write ? query.for_update : query
      end

      def existing_relationship(source:, target:)
        query = Legion::Data::Model::Relationship.where(name: NAME).or(trigger_id: source, action_id: target)
        rows = locked(query).limit(2).all
        return if rows.empty?

        row = rows.first
        expected = relationship_attributes(source: source, target: target)
        unless rows.one? && expected.all? { |key, value| row[key] == value } && row[:conditions] && Legion::JSON.load(row[:conditions]) == READY
          raise Conflict, 'A different or duplicate relationship already owns the GAIA review name or endpoints'
        end

        row
      rescue Legion::JSON::ParseError
        raise Conflict, 'The GAIA review relationship has invalid conditions', cause: nil
      end

      def relationship_attributes(source:, target:)
        {
          name: NAME, relationship_type: TYPE, trigger_id: source, action_id: target, allow_new_chains: true,
          delay: 0, transformation: nil, engine: nil, chain_id: nil, debug: false
        }
      end

      def activation_boundary(row:)
        return unless row && row[:options]

        metadata = Legion::JSON.load(row[:options])
        unless metadata.is_a?(Hash) && metadata.keys == [:after_task_id] && metadata[:after_task_id].is_a?(Integer) && !metadata[:after_task_id].negative?
          raise Conflict, 'Invalid GAIA review activation boundary'
        end

        metadata[:after_task_id]
      rescue Legion::JSON::ParseError
        raise Conflict, 'Invalid GAIA review activation boundary', cause: nil
      end

      # A delayed check from a disabled interval must never become a new
      # review. Advance the boundary only when starting an active interval.
      def activate(source:, target:, row:, previous:)
        latest = Legion::Data::Model::Task.where(function_id: source).max(:id)
        options = Legion::JSON.dump({ after_task_id: [latest, previous, 0].compact.max })
        attrs = { active: true, status: 'active', options: options }
        if row
          # Sequel returns nil when the activation boundary is already current.
          row.update(attrs)
          return row
        end

        Legion::Data::Model::Relationship.create(
          **relationship_attributes(source: source, target: target), conditions: Legion::JSON.dump(READY), **attrs
        )
      end

      def reconcile(source:, target:, row:, client:)
        boundary = activation_boundary(row: row)
        route = client.relationship_status(relationship_id: row.id, include_disabled: true) if row && client
        raise Conflict, "Cannot validate the Synapse route (#{route[:reason]})" if route && route[:success] != true && @mode != :disable

        action = requested_change(row: row, enrolled: route&.dig(:enrolled))
        changed = @write && action != :unchanged
        if changed && action == :disable
          row.update(active: false, status: 'inactive')
        elsif changed
          row = activate(source: source, target: target, row: row, previous: boundary)
          route = client.enroll_relationship(relationship_id: row.id)
          unless route[:success] == true && route[:relationship_id] == row.id && route[:synapse_id].is_a?(Integer) && route[:synapse_id].positive?
            raise Conflict, "Could not enroll the GAIA review relationship (#{route[:reason]})"
          end
        end
        {
          success: true, name: NAME, status: workflow_status(row: row, route: route), action: action, changed: changed, dry_run: @dry_run,
          trigger_id: source, action_id: target, relationship_id: row&.id, synapse_id: route&.dig(:synapse_id),
          after_task_id: activation_boundary(row: row)
        }
      end

      def requested_change(row:, enrolled:)
        return :unchanged if %i[status history].include?(@mode)
        return row && row[:active] ? :disable : :unchanged if @mode == :disable
        return :create unless row
        return :enable unless row[:active]

        enrolled ? :unchanged : :enroll
      end

      def workflow_status(row:, route:)
        return :absent unless row
        return :disabled unless row[:active]

        route && !route[:synapse_id] ? :unenrolled : :enabled
      end

      def configured_tenant
        tenant = Legion::Settings[:data][:tenant_id]
        return tenant if tenant.nil? || (tenant.is_a?(String) && !tenant.strip.empty?)

        raise Conflict, 'Configure a nonempty data.tenant_id or leave it unset'
      end

      # Count potential inputs independently of recorded deliveries. A
      # second wrapper, even an inactive one, makes enrollment ambiguous.
      def eligible_workflow_count(tenant:, review_action:)
        active = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.active_functions
        %i[extensions runners functions].each do |table|
          scope = Sequel[table][:tenant_id]
          active = active.where(Sequel.|({ scope => nil }, { scope => tenant }))
        end

        model = Legion::Extensions::Synapse::Data::Model::Synapse
        routes = Sequel[:synapses]
        edges = Sequel[:relationships]
        sibling = model.from(Sequel.as(:synapses, :other)).where(Sequel[:other][:relationship_id] => routes[:relationship_id])
                       .exclude(Sequel[:other][:id] => routes[:id]).select(1)
        model.join(:relationships, id: routes[:relationship_id])
             .join(active.as(:source), id: routes[:source_function_id])
             .join(active.as(:target), id: routes[:target_function_id])
             .where(routes[:status] => 'active', routes[:origin] => 'explicit', edges[:active] => true,
                    edges[:trigger_id] => routes[:source_function_id], edges[:action_id] => routes[:target_function_id],
                    Sequel[:target][:remote_invocable] => true)
             .where(Sequel.|({ edges[:allow_new_chains] => true }, Sequel.~(edges[:chain_id] => nil)))
             .where(Sequel.|({ edges[:name] => nil }, Sequel.~(edges[:name] => NAME)))
             .exclude(edges[:relationship_type] => TYPE)
             .exclude(routes[:source_function_id] => review_action)
             .exclude(routes[:target_function_id] => review_action)
             .exclude(sibling.exists).count
      end

      def history(result:, client:, tenant:)
        # The activation boundary is catalog-wide. A history read may expose
        # only review tasks verified for this host's configured tenant.
        summary = result.slice(:success, :name, :status, :relationship_id, :synapse_id, :changed, :eligible_workflow_count)
        unless result[:status] == :enabled
          evidence = result[:status] == :disabled ? :disabled : :not_enrolled
          return summary.merge(evidence: evidence, review_count: 0, challenge_count: 0, reviews: [], challenges: [])
        end

        report = verified_history(client: client, tenant: tenant)
        reviews = report.fetch(:reviews).map { |row| row.slice(:task_id, :measured, :check_count, :recovery_count) }
        ids = reviews.map { |row| row.fetch(:task_id) }
        challenges = (report.fetch(:checks) + report.fetch(:recoveries)).filter_map do |row|
          next unless ids.include?(row[:review_task_id]) && row[:challenge_id] && row[:challenge_verdict]

          row.slice(:review_task_id, :synapse_id, :relationship_id, :proposal_id, :challenge_id)
             .merge(verdict: row[:challenge_verdict], grade: row[:challenge_outcome], **delivery_outcomes(row: row))
        end
        challenges.uniq! { |row| row[:challenge_id] }
        evidence = reviews.any? { |row| row[:measured] } ? :verified : :no_evidence
        summary.merge(evidence: evidence, review_count: reviews.size, challenge_count: challenges.size, reviews: reviews, challenges: challenges)
      end

      # Synapse 0.4.52 can identify the delivery that graded a prediction.
      # A historical grade or a later recovery cannot supply a missing observation.
      def delivery_outcomes(row:, **)
        predicted, observed, grade = row.values_at(:predicted_outcome, :observed_outcome, :challenge_outcome)
        return {} unless row[:proposal_id] && %w[failed success].include?(predicted)
        return {} unless grade.nil? || %w[correct incorrect].include?(grade)
        return {} unless observed.nil? || %w[failed success].include?(observed)
        return {} if observed && grade != (observed == predicted ? 'correct' : 'incorrect')

        row.slice(:predicted_outcome, :observed_outcome).compact
      end

      def verified_history(client:, tenant:)
        Legion::Data.load_models unless Legion::Settings[:data][:models][:loaded]
        # Settings overlays merge a fresh data Hash on each read. Propagate
        # only the result of probing this connection for the scoped read.
        report = Legion::Settings.with_overlay(data: { connected: Legion::Data.connection.test_connection }) do
          client.workflow_reviews(tenant_id: tenant, include_reviews: true)
        end
        raise Conflict, 'Synapse workflow history is unavailable' unless report[:success] && report[:reviews].is_a?(Array)

        report
      end
    end
  end
end
