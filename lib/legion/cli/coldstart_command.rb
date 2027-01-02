# frozen_string_literal: true

require 'legion/cli/output'
require 'legion/cli/owner_request'
require 'thor'

module Legion
  module CLI
    class Coldstart < Thor
      include Legion::Logging::Helper
      include Legion::CLI::OwnerRequest

      def self.exit_on_failure?
        true
      end

      class_option :json,     type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color, type: :boolean, default: false, desc: 'Disable color output'
      class_option :verbose,  type: :boolean, default: false, aliases: ['-V'], desc: 'Verbose logging'

      desc 'ingest PATH...', 'Seed local agent memory or approve or revoke one file for the current person'
      long_desc <<~DESC
        Seed local agent memory from explicit Markdown files or directories.
        Storage requires an existing configured, nondefault local agent identity.
        Use --dry-run to preview without opening local storage.
        Use --approve with one Markdown or text file to authorize its current revision.
        Use --purpose release_check with a JSON file to authorize only a release check.
        Use --revoke with the same path and purpose to remove the approval.

        Approval and revocation require the local GAIA service and its current human identity.
        Only the local command reads the selected file. No path or content travels over HTTP.
      DESC
      option :dry_run, type: :boolean, default: false, desc: 'Preview without saving or contacting the daemon'
      option :pattern, type: :string, desc: 'Glob for an explicit directory preview'
      option :approve, type: :boolean, default: false, desc: 'Approve one exact file revision'
      option :revoke, type: :boolean, default: false, desc: 'Remove a local approval for this path, even if the file was deleted'
      option :purpose, type: :string, enum: %w[reference release_check], default: 'reference', desc: 'Permitted use of the document'
      option :expires_at, type: :string, desc: 'Optional approval expiry in ISO 8601 with time zone'
      option :host, type: :string, default: '127.0.0.1', enum: %w[127.0.0.1 ::1 localhost], desc: 'Local daemon address'
      option :port, type: :numeric, default: 4567, desc: 'Local daemon API port'
      option :tls, type: :boolean, default: false, desc: 'Use HTTPS'
      option :identity_token_file, type: :string, desc: 'Owner-only file with a Legion human JWT'
      option :project, type: :string, desc: 'Project name assigned by the daemon to this owner'
      def ingest(*paths)
        prepare_output
        require_paths!(paths)

        if options[:approve] || options[:revoke]
          raise Legion::CLI::Error, 'Choose exactly one file and one action' unless paths.one? && options[:approve] != options[:revoke]
          raise Legion::CLI::Error, 'Use --dry-run without --approve or --revoke' if options[:dry_run]
          raise Legion::CLI::Error, 'Only an approval can have an expiry' if options[:expires_at] && options[:revoke]

          change_approval!(path: File.expand_path(paths.first))
        else
          Legion::CLI::Connection.ensure_settings(resolve_secrets: false) unless options[:dry_run]
          require_coldstart!
          paths.each { |path| ingest_document(path: File.expand_path(path), store_traces: !options[:dry_run]) }
        end
      rescue Legion::CLI::Error => e
        handle_exception(e, level: :warn, operation: :coldstart)
        formatter.error(e.message)
        raise SystemExit, 1, cause: nil
      end
      default_task :ingest

      desc 'preview PATH...', 'Preview explicit Markdown files or directories locally'
      def preview(*paths)
        prepare_output
        require_paths!(paths)
        require_coldstart!
        paths.each { |path| ingest_document(path: File.expand_path(path), store_traces: false) }
      rescue Legion::CLI::Error => e
        handle_exception(e, level: :warn, operation: :coldstart)
        formatter.error(e.message)
        raise SystemExit, 1, cause: nil
      end

      desc 'status', 'Show this standalone process. Use legionio ai gaia status --json for the active service.'
      def status
        prepare_output
        out = formatter
        require_coldstart!
        progress = Legion::Extensions::Coldstart::Runners::Coldstart.coldstart_progress

        if json_output?
          out.json(progress.merge(runtime: 'standalone'))
        else
          out.header('Cold Start Status (standalone process)')
          out.info('Use legionio ai gaia status --json for active service progress.')
          out.spacer
          out.detail({
                       'Firmware Loaded'   => progress[:firmware_loaded],
                       'Imprint Active'    => progress[:imprint_active],
                       'Imprint Progress'  => "#{(progress[:imprint_progress] * 100).round(1)}%",
                       'Observation Count' => progress[:observation_count],
                       'Calibration State' => progress[:calibration_state],
                       'Current Layer'     => progress[:current_layer]
                     })
        end
      end

      no_commands do # rubocop:disable Metrics/BlockLength
        def formatter
          @formatter ||= Legion::CLI::Output::Formatter.new(
            json:  json_output?,
            color: !(options[:no_color] || parent_options&.[](:no_color))
          )
        end

        def json_output?
          options[:json] || parent_options&.[](:json)
        end

        def require_paths!(paths)
          raise Legion::CLI::Error, 'Specify a file or directory' if paths.empty? || paths.any? { |path| path.strip.empty? }
        end

        def ingest_document(path:, store_traces:, **)
          reader = Legion::Extensions::Coldstart::Ingest.new
          if File.file?(path)
            result = store_traces ? reader.ingest_file(file_path: path, store_traces: true) : reader.preview_ingest(file_path: path)
            render_file_result(formatter, result, store_traces: store_traces)
          elsif File.directory?(path)
            selection = { dir_path: path, store_traces: store_traces }
            selection[:pattern] = options[:pattern] if options[:pattern]
            result = reader.ingest_directory(**selection)
            render_directory_result(formatter, result, store_traces: store_traces)
          else
            raise Legion::CLI::Error, 'Path not found'
          end
        end

        def change_approval!(path:, **)
          Legion::CLI::Connection.ensure_settings(resolve_secrets: false)
          require 'legion/apollo/local/reference'
          require 'legion/extensions/knowledge/helpers/approved_sources'

          context = source_binding(revoke: options[:revoke])
          store = Legion::Extensions::Knowledge::Helpers::ApprovalFile.new
          selected = { agent_id: context[:agent_id], scope: context[:scope], path: path, purpose: options[:purpose] }
          if options[:revoke]
            revision = store.revision(**selected, owner: context[:owner])
            removed = revision && store.revoke!(**selected, owner: context[:owner], revision: revision)
            raise Legion::CLI::Error, 'No matching approval could be removed' unless removed

            message = 'Approval removed. The next decision will check the updated permissions.'
          else
            approve_source!(selected: selected, context: context, store: store)
            message = 'Approved this revision. GAIA checks permission and freshness before use.'
          end
          json_output? ? formatter.json({ approved: !options[:revoke], purpose: options[:purpose] }) : formatter.success(message)
        end

        def approve_source!(selected:, context:, store:, **)
          row = Legion::Extensions::Knowledge::Helpers::ApprovedSources.approval(**selected, approved: true, expires_at: options[:expires_at])
          raise Legion::CLI::Error, 'Cannot approve this revision. Check file type, size, permissions and expiry.' unless row
          raise Legion::CLI::Error, 'Could not persist the approval in the local settings directory' unless store.grant!(row: row, owner: context[:owner])

          # Consent may change while fingerprinting a document. Recheck after
          # releasing the file lock and remove only this command's revision.
          begin
            confirmed = source_binding(revoke: false) == context
            raise Legion::CLI::Error, 'The active owner or permissions changed. Check the current identity before retrying.' unless confirmed
          ensure
            store.revoke!(**selected, owner: context[:owner], revision: row[:revision]) unless confirmed
          end
        end

        def source_binding(revoke:, **)
          request = revoke ? { revoke: true } : { approved: true }
          context = owner_request(path: '/api/coldstart/ingest', payload: request, conflict: 'A current GAIA owner binding is required')
          digests = %i[owner scope].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[0-9a-f]{64}\z/) }
          return context if digests && context[:agent_id].is_a?(String) && !context[:agent_id].strip.empty?

          raise Legion::CLI::Error, 'Missing or invalid GAIA owner binding'
        end

        def require_coldstart!
          require 'legion/extensions/coldstart'
        end

        def render_file_result(out, result, store_traces: false)
          if result[:error]
            out.error(result[:error])
            raise SystemExit, 1
          end

          if json_output?
            out.json(result)
            return
          end

          label = store_traces ? 'Local ingestion of' : 'Local preview of'
          out.header("#{label} #{File.basename(result[:file] || result[:file_path] || 'unknown')}")
          out.spacer
          out.detail({
                       'File'          => result[:file],
                       'Type'          => result[:file_type],
                       'Traces Parsed' => result[:traces_parsed] || result[:traces]&.size || 0,
                       'Traces Stored' => result[:traces_stored] || 0
                     })

          traces = result[:traces] || []
          return if traces.empty?

          out.spacer
          type_counts = traces.group_by { |t| t[:trace_type] }.transform_values(&:size)
          out.header('Trace Types')
          type_counts.sort_by { |_, v| -v }.each do |type, count|
            puts "  #{out.colorize(type.to_s.ljust(15), :cyan)} #{count}"
          end
        end

        def render_directory_result(out, result, store_traces: false)
          if result[:error]
            out.error(result[:error])
            raise SystemExit, 1
          end

          if json_output?
            out.json(result)
            return
          end

          label = store_traces ? 'Local directory ingestion of' : 'Directory preview of'
          out.header("#{label} #{result[:directory]}")
          out.spacer
          out.detail({
                       'Directory'    => result[:directory],
                       'Files Found'  => result[:files_found],
                       'Total Parsed' => result[:total_parsed],
                       'Total Stored' => result[:total_stored]
                     })

          files = result[:files] || []
          return if files.empty?

          out.spacer
          out.header('Files Processed')
          files.each { |f| puts "  #{f}" }
        end
      end
    end
  end
end
