# frozen_string_literal: true

require 'legion/data/local'
require 'legion/extensions/catalog'
require 'legion/extensions/helpers/segments'
require 'legion/settings'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Permissions
      SANDBOX_BASE = File.expand_path('~/.legionio/data').freeze

      DENY_LIST = [
        File.expand_path('~/.ssh'),
        File.expand_path('~/.gnupg'),
        File.expand_path('~/.aws/credentials')
      ].freeze

      class << self
        include Legion::Logging::Helper

        def sandbox_path(lex_name)
          File.join(SANDBOX_BASE, lex_name)
        end

        def allowed?(lex_name, path, access_type)
          expanded = File.expand_path(path)
          return false if denied?(expanded)
          return true if in_sandbox?(lex_name, expanded)
          return true if auto_approved?(lex_name: lex_name, expanded_path: expanded)
          return true if explicitly_approved?(lex_name, expanded, access_type)

          false
        end

        def approve(lex_name, path, access_type)
          approvals[approval_key(lex_name, path, access_type)] = true
          persist_approval(lex_name: lex_name, path: path, access_type: access_type, approved: true)
        end

        def deny(lex_name, path, access_type)
          approvals[approval_key(lex_name, path, access_type)] = false
          persist_approval(lex_name: lex_name, path: path, access_type: access_type, approved: false)
        end

        def approved?(lex_name, path, access_type)
          approvals[approval_key(lex_name, path, access_type)] == true
        end

        def add_auto_approve(lex_name, globs)
          auto_approve_globs[lex_name] ||= []
          auto_approve_globs[lex_name].concat(Array(globs))
        end

        def declared_paths(lex_name)
          declarations[lex_name] || { read_paths: [], write_paths: [] }
        end

        def register_paths(lex_name, read_paths: [], write_paths: [])
          declarations[lex_name] = { read_paths: Array(read_paths), write_paths: Array(write_paths) }
        end

        def reset!
          @approvals = {}
          @auto_approve_globs = {}
          @declarations = {}
        end

        private

        def approvals
          @approvals ||= {}
        end

        def auto_approve_globs
          @auto_approve_globs ||= {}
        end

        def declarations
          @declarations ||= {}
        end

        def denied?(expanded_path)
          DENY_LIST.any? { |denied| expanded_path.start_with?(denied) || expanded_path == denied }
        end

        def in_sandbox?(lex_name, expanded_path)
          expanded_path.start_with?(sandbox_path(lex_name))
        end

        def auto_approved?(lex_name:, expanded_path:, **)
          global = Legion::Settings.dig(:permissions, :auto_approve)
          configured = auto_approve_globs.fetch(lex_name) do
            path = Legion::Extensions::Helpers::Segments.derive_segments(lex_name).map(&:to_sym)
            Legion::Settings[:extensions].dig(*path, :permissions, :auto_approve)
          end
          [global, configured].any? do |globs|
            next false unless globs.is_a?(Array)

            globs.any? do |glob|
              next false unless glob.is_a?(String)

              normalized = glob.end_with?('**') ? "#{glob}/*" : glob
              File.fnmatch(normalized, expanded_path, File::FNM_PATHNAME)
            end
          end
        end

        def explicitly_approved?(lex_name, expanded_path, access_type)
          approvals.any? do |key, approved|
            next false unless approved

            k_lex, k_path, k_type = key.split('|', 3)
            k_lex == lex_name && k_type == access_type.to_s && expanded_path.start_with?(k_path)
          end
        end

        def approval_key(lex_name, path, access_type)
          "#{lex_name}|#{path}|#{access_type}"
        end

        def persist_approval(lex_name:, path:, access_type:, approved:, **)
          return unless Legion::Data::Local.connected?

          Legion::Extensions::Catalog.register_local_migrations!
          require 'legion/data/models/local/extension_permission'

          permissions = Legion::Data::Model::Local::ExtensionPermission.on(database: Legion::Data::Local.connection)
          now = Time.now
          permissions.insert_conflict(target: %i[lex_name path access_type], update: { approved: approved, updated_at: now })
                     .insert(lex_name: lex_name, path: path, access_type: access_type.to_s, approved: approved, created_at: now, updated_at: now)
        rescue Sequel::Error, IOError, SystemCallError => e
          handle_exception(e, level: :warn, operation: :persist_approval, lex_name: lex_name)
          nil
        end
      end
    end
  end
end
