# frozen_string_literal: true

require 'net/http'
require 'json'

begin
  require 'legion/cli/chat_command'
rescue LoadError
  nil
end

module Legion
  module CLI
    class Chat
      module Tools
        class TriggerDream < Legion::Tools::Base
          tool_name 'legion.trigger_dream'
          description 'Trigger or view dream cycles on the running Legion daemon. Dream cycles consolidate ' \
                      'memory traces, detect contradictions, walk associations, and promote knowledge to Apollo. ' \
                      'Use action "trigger" to start a new cycle, or "journal" to view the most recent dream report.'
          input_schema({
                         type:       'object',
                         properties: {
                           action: { type: 'string', description: 'Action: "trigger" (default) to run dream cycle, "journal" to view latest dream report' }
                         },
                         required:   []
                       })

          DEFAULT_PORT = 4567
          DEFAULT_HOST = '127.0.0.1'

          DREAM_RUNNER = 'Legion::Extensions::Agentic::Imagination::Dream::Runners::DreamCycle'
          DREAM_FUNCTION = 'execute_dream_cycle'

          def self.call(action: 'trigger')
            case action.to_s
            when 'journal' then handle_journal
            else handle_trigger
            end
          rescue Errno::ECONNREFUSED
            'Legion daemon not running (cannot reach API).'
          rescue StandardError => e
            Legion::Logging.warn("TriggerDream#execute failed: #{e.message}")
            "Error: #{e.message}"
          end

          def self.handle_trigger
            body = ::JSON.generate({
                                     runner_class:  DREAM_RUNNER,
                                     function:      DREAM_FUNCTION,
                                     async:         true,
                                     check_subtask: false,
                                     generate_task: false
                                   })
            response = api_post('/api/tasks', body)
            result = response[:data]
            if result.is_a?(Hash) && result[:success] == false
              return "Dream trigger failed: #{result.dig(:error, :message) || result[:status] || 'unknown error'}"
            end
            return "Dream cycle triggered. #{format_task_id(response)}" if result

            "Dream trigger failed: #{response.dig(:error, :message) || 'unknown error'}"
          end

          def self.handle_journal
            journal_path = find_latest_journal
            return 'No dream journal entries found.' unless journal_path

            content = File.read(journal_path, encoding: 'utf-8')
            truncate(content, 2000)
          end

          def self.find_latest_journal
            paths = dream_log_dirs.flat_map { |dir| Dir.glob(File.join(dir, 'dream-*.md')) }
            paths.last
          end

          def self.dream_log_dirs
            dirs = []
            dirs << File.expand_path('logs/dreams', gem_path) if gem_path
            dirs << File.expand_path('.legion/dreams', Dir.pwd)
            dirs << File.expand_path('~/.legionio/dreams')
            dirs.select { |d| Dir.exist?(d) }
          end

          def self.gem_path
            spec = Gem::Specification.find_by_name('lex-agentic-imagination')
            spec&.gem_dir
          rescue Gem::MissingSpecError
            nil
          end

          def self.format_task_id(response)
            task_id = response.dig(:data, :task_id) || response.dig(:data, :id)
            task_id ? "Task ID: #{task_id}" : ''
          end

          def self.truncate(text, max)
            text.length > max ? "#{text[0..(max - 4)]}..." : text
          end

          def self.api_post(path, body)
            uri = URI("http://#{DEFAULT_HOST}:#{api_port}#{path}")
            http = Net::HTTP.new(uri.host, uri.port)
            http.open_timeout = 5
            http.read_timeout = 10
            request = Net::HTTP::Post.new(uri.path, 'Content-Type' => 'application/json')
            request.body = body
            response = http.request(request)
            ::JSON.parse(response.body, symbolize_names: true)
          end

          def self.api_port
            Legion::Settings[:api]&.dig(:port) || DEFAULT_PORT
          rescue StandardError
            DEFAULT_PORT
          end
        end
      end
    end
  end
end
