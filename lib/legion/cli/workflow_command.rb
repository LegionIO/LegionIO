# frozen_string_literal: true

require 'legion/cli/connection'
require 'legion/cli/output'
require 'legion/json'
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

      RECEIPT_MAX_BYTES = 64 * 1024
      RECEIPT_KEYS = %i[active adopted_before chain_id definition_digest relationship_ids revision success].freeze

      check_unknown_options! only: [:github_eval]

      desc 'github-eval', 'Schedule configured GitHub repositories for independent Eval checks through Tasker and Synapse'
      option :status, type: :boolean, desc: 'Inspect the relationship and schedules (default)'
      option :history, type: :boolean, desc: 'Show the latest poll, evaluation and verified issue reference status'
      option :limit, type: :numeric, desc: 'Maximum issue reviews to return with --history (defaults to Synapse settings)'
      option :enable, type: :boolean, desc: 'Reconcile schedules. Tasker 0.4.9+ keeps evaluations queued if interrupted during broker confirmation'
      option :disable, type: :boolean, desc: 'Stop new polls and deliveries while retaining history'
      option :dry_run, type: :boolean, desc: 'Preview the change without writing (defaults to enable)'
      def github_eval(**)
        require 'legion/workflow/github_eval'

        managed_workflow(installer: Legion::Workflow::GithubEval, operation: :github_eval, limit: options[:limit]) do |out, mode, result|
          out.detail(result.except(:schedules, :issue_reviews))
          fields = if mode == :history
                     %i[repository poll_task_id poll_status queued_poll_ids source_task_id evaluation_task_id evaluation_status signal_id outcome]
                   else
                     %i[repository schedule_id active interval_seconds planned_interval_seconds overlap_policy planned_overlap_policy action]
                   end
          out.table(fields.map(&:to_s), result[:schedules].map { |row| row.values_at(*fields) }) if result[:schedules].any?
          show_issue_reviews(out: out, report: result.fetch(:issue_reviews)) if mode == :history
        end
      end

      desc 'install FILE', 'Install a workflow from a YAML manifest'
      option :expected_revision, type: :string, desc: 'Compare the current stored graph revision before writing'
      option :activate, type: :boolean, desc: 'Explicitly activate or deactivate the reconciled graph'
      def install(file, **)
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

          kwargs = { expected_revision: options[:expected_revision], activate: options[:activate] }.compact
          result = Legion::Workflow::Loader.new.install(manifest, **kwargs)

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

      desc 'preview FILE', 'Preview a workflow without changing stored graph configuration'
      option :expected_revision, type: :string, desc: 'Compare the current stored graph revision'
      option :activate, type: :boolean, desc: 'Preview explicit graph activation or deactivation'
      def preview(file, **)
        out = formatter
        with_review_data(read_only: true, include_chain: true) do
          require 'legion/workflow/manifest'
          require 'legion/workflow/loader'

          raise Legion::CLI::Error, "File not found: #{file}" unless File.file?(file)

          manifest = Legion::Workflow::Manifest.new(path: file)
          result = Legion::Workflow::Loader.new.preview(manifest: manifest, expected_revision: options[:expected_revision], activate: options[:activate])
          options[:json] ? out.json(result) : out.detail(result)
          raise SystemExit, 1 unless result[:success]
        end
      end

      desc 'withdraw NAME', 'Deactivate the existing workflow identities and retain history'
      option :expected_revision, type: :string, required: true, desc: 'Current stored graph revision from status or preview'
      option :adopted_before_file, type: :string,
                                   desc: 'Local JSON Loader install receipt used to restore an inactive adopted relationship'
      def withdraw(name, **)
        out = formatter
        with_data do
          require 'legion/workflow/loader'

          loader = Legion::Workflow::Loader.new
          adopted_before = adopted_before_from_file(name: name, loader: loader) if options[:adopted_before_file]
          result = loader.withdraw(name: name, expected_revision: options[:expected_revision], adopted_before: adopted_before)
          json_mode? ? out.json(result) : out.detail(result)
          raise SystemExit, 1 unless result[:success]
        end
      end

      desc 'receipt-export NAME', 'Validate a saved Formatter install detail and export its adopted receipt without changing the workflow graph'
      option :expected_revision, type: :string, required: true, desc: 'Current active stored graph revision from the install receipt'
      option :from_detail, type: :string, required: true, desc: 'Saved local Formatter detail from the successful install'
      option :output, type: :string, required: true, desc: 'New local JSON file for a later receipt-backed withdrawal'
      def receipt_export(name, **)
        out = formatter
        with_review_data(read_only: true, include_chain: true) do
          require 'legion/workflow/adoption_receipt'
          require 'legion/workflow/loader'

          receipt = Legion::Workflow::AdoptionReceipt.load_detail_file(path: options[:from_detail])
          validation = Legion::Workflow::Loader.new.validate_adopted_receipt(name: name, expected_revision: options[:expected_revision], receipt: receipt)
          unless validation[:success]
            out.error("Receipt export failed: #{validation[:error]}")
            raise SystemExit, 1
          end

          output = Legion::Workflow::AdoptionReceipt.write_json_file(path: options[:output], receipt: receipt)
          result = validation.slice(:success, :chain_id, :relationship_ids, :revision).merge(
            output:         output,
            receipt_sha256: Legion::Workflow::AdoptionReceipt.digest(receipt: receipt)
          )
          json_mode? ? out.json(result) : out.detail(result)
        end
      rescue Legion::Workflow::AdoptionReceipt::Error => e
        out.error(e.message)
        raise SystemExit, 1, cause: nil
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
            if json_mode?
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
        def adopted_before_from_file(name:, loader:)
          path = options[:adopted_before_file]
          raise Legion::CLI::Error, 'adopted-before receipt must be a local file' unless path.is_a?(String) && ::File.file?(path)
          raise Legion::CLI::Error, 'adopted-before receipt exceeds 64 KiB' if ::File.size(path) > RECEIPT_MAX_BYTES

          receipt = Legion::JSON.load(::File.read(path))
          validate_adopted_before_receipt!(receipt: receipt, name: name, loader: loader)
          receipt.fetch(:adopted_before)
        rescue Legion::JSON::ParseError
          raise Legion::CLI::Error, 'adopted-before receipt must contain one JSON object'
        rescue Errno::ENOENT, Errno::EACCES, Errno::EISDIR
          raise Legion::CLI::Error, 'adopted-before receipt must be a readable local file'
        end

        def validate_adopted_before_receipt!(receipt:, name:, loader:)
          unless receipt.is_a?(Hash) && receipt.keys.sort == RECEIPT_KEYS && receipt[:success] == true && receipt[:active] == true &&
                 receipt[:chain_id].is_a?(Integer) && receipt[:chain_id].positive? && receipt[:relationship_ids].is_a?(Array) &&
                 receipt[:relationship_ids].all? { |id| id.is_a?(Integer) && id.positive? } &&
                 receipt[:relationship_ids].uniq == receipt[:relationship_ids] && canonical_digest?(receipt[:definition_digest]) &&
                 canonical_digest?(receipt[:revision])
            raise Legion::CLI::Error, 'adopted-before receipt is not an exact successful Loader install receipt'
          end

          adopted = receipt[:adopted_before]
          unless adopted.is_a?(Array) && adopted.size == receipt[:relationship_ids].size &&
                 adopted.map { |entry| valid_adopted_before_entry?(entry: entry, chain_id: receipt[:chain_id]) }.all? &&
                 adopted.map { |entry| entry.dig(:before, :id) }.sort == receipt[:relationship_ids].sort
            raise Legion::CLI::Error, 'adopted-before receipt does not describe the installed relationship rows'
          end

          current = loader.status(name)
          return if current[:success] == true && current[:chain_id] == receipt[:chain_id] && current[:revision] == options[:expected_revision]

          raise Legion::CLI::Error, 'adopted-before receipt does not match the current workflow revision'
        end

        def valid_adopted_before_entry?(entry:, chain_id:)
          before = entry[:before] if entry.is_a?(Hash) && entry.keys.sort == %i[after before]
          after = entry[:after] if entry.is_a?(Hash)
          fields = Legion::Workflow::Loader::CONFIG_FIELDS
          before.is_a?(Hash) && after.is_a?(Hash) && before.keys.sort == fields.sort && after.keys.sort == fields.sort &&
            before[:id].is_a?(Integer) && before[:id].positive? && before[:chain_id].nil? && before[:active] == false &&
            after[:id] == before[:id] && after[:chain_id] == chain_id && after[:relationship_type] == 'chain' &&
            after[:allow_new_chains] == false
        end

        def canonical_digest?(value)
          value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
        end
      end

      no_commands do
        def managed_workflow(installer:, operation:, **inputs)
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
          plan = installer.new(mode: mode, dry_run: options[:dry_run] == true, **inputs)
          result = with_review_data(read_only: %i[status history].include?(mode) || options[:dry_run]) { plan.call }
          return out.json(result) if out.json_mode

          yield out, mode, result
        rescue Legion::CLI::Error, installer::Conflict => e
          handle_exception(e, level: :warn, operation: operation)
          out.error(e.message)
          raise SystemExit, 1, cause: nil
        end

        # Enrollment operates on an existing shared catalog. The broader
        # ensure_data path also migrates and opens the private local store.
        def with_review_data(read_only:, include_chain: false, **)
          directory = options[:config_dir] || parent_options&.[](:config_dir)
          if directory && (directory.strip.empty? || !Dir.exist?(File.expand_path(directory)))
            raise Legion::CLI::Error, 'The selected config directory does not exist'
          end

          Legion::CLI::Connection.config_dir = directory if directory
          Legion::CLI::Connection.log_level = 'error'
          Legion::CLI::Connection.with_shared_data(read_only: read_only) do
            require 'legion/data/models/extension'
            require 'legion/data/models/runner'
            require 'legion/data/models/relationship'
            require 'legion/data/models/task'
            require 'legion/data/models/chain' if include_chain
            yield
          end
        rescue Sequel::Error => e
          handle_exception(e, level: :error, operation: :workflow_setup)
          raise Legion::CLI::Error, 'Could not read or update the registered workflow. Check the shared database and extension migrations.', cause: nil
        end
      end

      no_commands do
        def show_issue_reviews(out:, report:)
          return out.info("Issue reviews unavailable (#{report[:reason]}).") unless report[:available]
          return out.info('No issue reviews in the current window.') if report[:reviews].empty?

          out.header('Issue references')
          fields = %i[repository issue_number change_number status eligible_reference source_task_id task_id challenge_id challenge_outcome]
          out.table(fields.map(&:to_s), report[:reviews].map { |row| row.values_at(*fields) })
        end

        def formatter
          @formatter ||= Output::Formatter.new(json: options[:json], color: !options[:no_color])
        end

        def json_mode?
          options[:json] || parent_options&.[](:json)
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
