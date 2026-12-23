# frozen_string_literal: true

require 'legion/cli/connection'
require 'legion/cli/output'
require 'legion/logging/helper'
require 'thor'

module Legion
  module CLI
    class Workflow < Thor
      include Legion::Logging::Helper

      def self.exit_on_failure?
        true
      end

      class_option :json, type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color, type: :boolean, default: false, desc: 'Disable color output'
      class_option :config_dir, type: :string, desc: 'Config directory path'

      check_unknown_options! only: :gaia_review

      desc 'gaia-review', 'Inspect or enable the ready-goal review through Tasker and Synapse'
      option :status, type: :boolean, desc: 'Inspect the existing workflow without changing it (default)'
      option :history, type: :boolean, desc: 'Show verified review counts and Synapse challenges for the configured tenant'
      option :enable, type: :boolean, desc: 'Enable after verifying Executive receipts and updating all consumers to Tasker 0.4.2+ and Synapse 0.4.43+'
      option :disable, type: :boolean, desc: 'Stop new reviews and keep the relationship and its history'
      option :dry_run, type: :boolean, desc: 'Preview the change without writing (defaults to enable)'
      def gaia_review(**)
        require 'legion/workflow/gaia_review'

        out = Legion::CLI::Output::Formatter.new(json:  options[:json] || parent_options&.[](:json),
                                                 color: !(options[:no_color] || parent_options&.[](:no_color)))
        if Legion::Logging.current_settings.empty?
          Legion::CLI::Connection.ensure_logging
          Legion::Logging.log.reopen($stderr)
        end
        modes = %i[status history enable disable].select { |name| options[name] }
        raise Legion::CLI::Error, 'Choose only one of --status, --history, --enable or --disable' if modes.size > 1
        raise Legion::CLI::Error, 'Use --dry-run only with --enable or --disable' if options[:dry_run] && (options[:status] || options[:history])

        mode = modes.first || (options[:dry_run] ? :enable : :status)
        plan = Legion::Workflow::GaiaReview.new(mode: mode, dry_run: options[:dry_run] == true)
        result = with_review_data(read_only: %i[status history].include?(mode) || options[:dry_run]) { plan.call }
        return out.json(result) if out.json_mode
        return show_review_history(out: out, result: result) if mode == :history

        out.detail(result.except(:eligible_workflow_count))
        show_eligible_workflows(out: out, result: result)
      rescue Legion::CLI::Error, Legion::Workflow::GaiaReview::Conflict => e
        handle_exception(e, level: :warn, operation: :gaia_review)
        out.error(e.message)
        raise SystemExit, 1, cause: nil
      end

      desc 'install FILE', 'Install a workflow from a YAML manifest'
      def install(file)
        out = formatter
        with_data do
          require 'legion/workflow/manifest'
          require 'legion/workflow/loader'

          unless File.exist?(file)
            out.error("File not found: #{file}")
            raise SystemExit, 1
          end

          manifest = Legion::Workflow::Manifest.new(path: file)
          unless manifest.valid?
            manifest.errors.each { |e| out.error(e) }
            raise SystemExit, 1
          end

          result = Legion::Workflow::Loader.new.install(manifest)

          if result[:success]
            if options[:json]
              out.json(result)
            else
              out.success("Workflow '#{manifest.name}' installed " \
                          "(chain_id=#{result[:chain_id]}, #{result[:relationship_ids].size} relationships)")
            end
          else
            out.error("Install failed: #{result[:error]}")
            raise SystemExit, 1
          end
        end
      end

      desc 'list', 'List installed workflows'
      def list
        out = formatter
        with_data do
          require 'legion/workflow/loader'

          workflows = Legion::Workflow::Loader.new.list
          if options[:json]
            out.json(workflows)
          else
            rows = workflows.map { |w| [w[:id].to_s, w[:name].to_s, w[:relationships].to_s] }
            out.table(%w[chain_id name relationships], rows)
          end
        end
      end
      default_task :list

      desc 'uninstall NAME', 'Uninstall a workflow by name'
      option :confirm, type: :boolean, default: false, aliases: ['-y'], desc: 'Skip confirmation'
      def uninstall(name)
        out = formatter
        with_data do
          require 'legion/workflow/loader'

          unless options[:confirm]
            out.warn("This will delete workflow '#{name}' and all its relationships")
            print '  Continue? [y/N] '
            response = $stdin.gets&.chomp
            unless response&.downcase == 'y'
              out.warn('Aborted')
              return
            end
          end

          result = Legion::Workflow::Loader.new.uninstall(name)

          if result[:success]
            out.success("Workflow '#{name}' uninstalled (#{result[:deleted_relationships]} relationships removed)")
          else
            out.error("Workflow '#{name}' not found")
            raise SystemExit, 1
          end
        end
      end

      desc 'status NAME', 'Show workflow chain details'
      def status(name)
        out = formatter
        with_data do
          require 'legion/workflow/loader'

          result = Legion::Workflow::Loader.new.status(name)

          if result[:success]
            if options[:json]
              out.json(result)
            else
              puts "Workflow: #{result[:name]} (chain_id=#{result[:chain_id]})"
              rows = result[:relationships].map do |r|
                [r[:id].to_s, r[:name].to_s, r[:trigger].to_s, r[:action].to_s,
                 r[:conditions] ? 'yes' : 'no', r[:active] ? 'active' : 'inactive']
              end
              out.table(%w[id name trigger action conditions active], rows)
            end
          else
            out.error("Workflow '#{name}' not found")
            raise SystemExit, 1
          end
        end
      end

      no_commands do
        # Enrollment operates on an existing shared catalog. The broader
        # ensure_data path also migrates and opens the private local store.
        def with_review_data(read_only:)
          directory = options[:config_dir] || parent_options&.[](:config_dir)
          if directory && (directory.strip.empty? || !Dir.exist?(File.expand_path(directory)))
            raise Legion::CLI::Error, 'The selected config directory does not exist'
          end

          Legion::CLI::Connection.config_dir = directory if directory
          Legion::CLI::Connection.log_level = 'error'
          Legion::CLI::Connection.ensure_settings
          require 'legion/data'

          opened = !Legion::Data.connected?
          overrides = { dev_fallback: false }
          overrides[:readonly] = true if read_only
          Legion::Settings.with_overlay(data: overrides) do
            Legion::Data::Connection.setup if opened
            require 'legion/data/models/extension'
            require 'legion/data/models/runner'
            require 'legion/data/models/relationship'
            require 'legion/data/models/task'
            yield
          ensure
            Legion::Data::Connection.shutdown if opened
          end
        rescue Sequel::Error => e
          handle_exception(e, level: :error, operation: :gaia_workflow_setup)
          raise Legion::CLI::Error, 'Could not read or update the registered workflow. Check the shared database and extension migrations.', cause: nil
        end

        def show_eligible_workflows(out:, result:)
          count = result[:eligible_workflow_count]
          return if count.nil?

          out.detail({ 'Eligible independent workflows' => count })
          return unless count.zero?

          out.info('To enroll intended workflows, add their approved relationship IDs to extensions.synapse.crystallize.relationship_ids.')
        end

        def show_review_history(out:, result:)
          out.header('GAIA workflow review')
          out.detail({ 'Status' => result[:status], 'Relationship ID' => result[:relationship_id], 'Synapse ID' => result[:synapse_id],
                       'Verified reviews' => result[:review_count], 'Challenges' => result[:challenge_count] })
          show_eligible_workflows(out: out, result: result)
          return out.info('No Synapse route is enrolled for GAIA review.') if result[:evidence] == :not_enrolled
          return out.info('The review workflow is disabled. Its history is retained.') if result[:evidence] == :disabled
          return out.info('No verified review tasks in the current window.') if result[:reviews].empty?

          rows = result[:reviews].map { |review| review.values_at(:task_id, :measured, :check_count, :recovery_count) }
          out.table(['Review task', 'Measured', 'Checks', 'Recoveries'], rows)
          return out.info('The latest review completed with no eligible deliveries to measure.') unless result[:reviews].first[:measured]
          return out.info('No verified challenges in the latest review.') if result[:challenges].empty?

          rows = result[:challenges].map do |entry|
            [*entry.values_at(:review_task_id, :synapse_id, :proposal_id, :challenge_id, :verdict), entry[:grade] || 'pending']
          end
          out.table(['Review task', 'Synapse', 'Proposal', 'Challenge', 'Verdict', 'Grade'], rows)
        end

        def formatter
          @formatter ||= Output::Formatter.new(json: options[:json], color: !options[:no_color])
        end

        def with_data
          Connection.config_dir = options[:config_dir] if options[:config_dir]
          Connection.log_level = 'error'
          Connection.ensure_data
          yield
        rescue CLI::Error => e
          formatter.error(e.message)
          raise SystemExit, 1
        ensure
          Connection.shutdown
        end
      end
    end
  end
end
