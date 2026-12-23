# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging/helper'
require 'legion/json'
require 'fileutils'
require 'legion/cli/chat_command'

module Legion
  module CLI
    class Chat
      module SessionStore
        SESSIONS_DIR = '~/.legion/sessions'

        class << self
          include Legion::Logging::Helper

          # Keep the positional calls used by earlier CLI and editor clients.
          def save(previous_session = nil, previous_name = nil, session: previous_session, name: previous_name, **)
            raise ArgumentError, 'session and name are required' if session.nil? || name.nil?

            FileUtils.mkdir_p(session_directory, mode: 0o700)

            messages = session.chat.messages.map(&:to_h)
            data = {
              name:              name,
              model:             session.model_id,
              stats:             session.stats,
              saved_at:          Time.now.iso8601,
              cwd:               Dir.pwd,
              message_count:     messages.size,
              summary:           generate_summary(messages),
              model_usage:       session.model_usage,
              cache_hits_tokens: session.cache_hits_tokens,
              messages:          messages
            }

            path = session_path(name: name)
            File.write(path, Legion::JSON.dump(data), perm: 0o600)
            path
          end

          def load(previous_name = nil, name: previous_name, **)
            path = session_path(name: name)
            raise Legion::CLI::Error, "Session not found: #{name}" unless File.exist?(path)

            Legion::JSON.load(File.read(path))
          end

          def restore(previous_session = nil, previous_data = nil, session: previous_session, data: previous_data, **)
            raise ArgumentError, 'session and data are required' if session.nil? || data.nil?

            require 'legion/cli/chat/session_recovery'

            recovery = Legion::CLI::Chat::SessionRecovery.recover(data[:messages] || [])
            session.chat.reset_messages!
            recovery[:messages].each do |msg|
              session.chat.add_message(**msg)
            end

            data[:recovery_state]   = recovery[:state]
            data[:recovery_message] = recovery[:recovery_message]
            data
          end

          def list(**)
            return [] unless Dir.exist?(session_directory)

            sessions = Dir.glob(File.join(session_directory, '*.json')).map do |path|
              name = File.basename(path, '.json')
              stat = File.stat(path)
              meta = read_session_meta(path)
              {
                name:          name,
                size:          stat.size,
                modified:      stat.mtime,
                message_count: meta[:message_count],
                summary:       meta[:summary],
                model:         meta[:model],
                cwd:           meta[:cwd]
              }
            end
            sessions.sort_by { |s| s[:modified] }.reverse
          end

          def latest(**)
            sessions = list
            raise Legion::CLI::Error, 'No saved sessions found.' if sessions.empty?

            sessions.first[:name]
          end

          def delete(previous_name = nil, name: previous_name, **)
            path = session_path(name: name)
            raise Legion::CLI::Error, "Session not found: #{name}" unless File.exist?(path)

            File.delete(path)
          end

          def session_path(previous_name = nil, name: previous_name, **)
            raise ArgumentError, 'name is required' if name.nil?

            File.join(session_directory, "#{name}.json")
          end

          private

          def session_directory
            File.expand_path(Legion::CLI::Chat::SessionStore::SESSIONS_DIR)
          end

          def generate_summary(messages)
            user_messages = messages.select { |m| m[:role]&.to_s == 'user' }
            return nil if user_messages.empty?

            first_msg = user_messages.first[:content].to_s.strip
            first_msg = "#{first_msg[0..120]}..." if first_msg.length > 120
            first_msg
          rescue EncodingError => e
            Legion::Exception::PrivateError.isolate(error: e, message: 'Session summary encoding failed') do |failure|
              handle_exception(failure, level: :warn, operation: :generate_summary, error_class: failure.error_class)
            end
            nil
          end

          def read_session_meta(path)
            raw = File.read(path, encoding: 'utf-8')
            data = Legion::JSON.load(raw)
            {
              message_count: data[:message_count] || data[:messages]&.size,
              summary:       data[:summary],
              model:         data[:model],
              cwd:           data[:cwd]
            }
          rescue SystemCallError, IOError, EncodingError, Legion::JSON::ParseError => e
            Legion::Exception::PrivateError.isolate(error: e, message: 'Could not read session metadata') do |failure|
              handle_exception(failure, level: :warn, operation: :read_session_meta, error_class: failure.error_class)
            end
            { message_count: nil, summary: nil, model: nil, cwd: nil }
          end
        end
      end
    end
  end
end
