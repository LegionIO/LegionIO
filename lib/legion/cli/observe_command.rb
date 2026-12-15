# frozen_string_literal: true

require 'legion/cli/command'
require 'legion/mcp/observer'

module Legion
  module CLI
    class ObserveCommand < Legion::CLI::Command
      namespace :observe

      desc 'stats', 'Show MCP tool usage statistics'
      def stats
        data = Legion::MCP::Observer.stats

        if options['json']
          cli_output.puts ::JSON.pretty_generate(serialize_stats(data))
          return
        end

        cli_output.puts 'MCP Tool Observation Stats'
        cli_output.puts '=' * 40
        cli_output.puts "Total Calls:  #{data[:total_calls]}"
        cli_output.puts "Tools Used:   #{data[:tool_count]}"
        cli_output.puts "Failure Rate: #{(data[:failure_rate] * 100).round(1)}%"
        cli_output.puts "Since:        #{data[:since]&.strftime('%Y-%m-%d %H:%M:%S')}"
        cli_output.puts

        return if data[:top_tools].empty?

        cli_output.puts 'Top Tools:'
        cli_output.puts '-' * 60
        cli_output.puts 'Tool                            Calls  Avg(ms)  Fails'
        cli_output.puts '-' * 60
        data[:top_tools].each do |tool|
          cli_output.puts format('%-30<name>s %6<calls>d %8<avg>d %6<fails>d',
                                 name: tool[:name], calls: tool[:call_count],
                                 avg: tool[:avg_latency_ms], fails: tool[:failure_count])
        end
      end

      desc 'recent', 'Show recent MCP tool calls'
      method_option :limit, type: :numeric, default: 20, aliases: '-n'
      def recent
        calls = Legion::MCP::Observer.recent(options['limit'] || 20)

        if options['json']
          cli_output.puts ::JSON.pretty_generate(calls.map { |c| serialize_call(c) })
          return
        end

        if calls.empty?
          cli_output.puts 'No recent tool calls recorded.'
          return
        end

        cli_output.puts 'Tool                           Duration  Status Time'
        cli_output.puts '-' * 70
        calls.reverse_each do |call|
          status = call[:success] ? 'OK' : 'FAIL'
          time = call[:timestamp]&.strftime('%H:%M:%S')
          cli_output.puts format('%-30<tool>s %6<dur>dms %7<st>s %<tm>s',
                                 tool: call[:tool_name], dur: call[:duration_ms], st: status, tm: time)
        end
      end

      desc 'reset', 'Clear all observation data'
      def reset
        cli_output.print 'Clear all observation data? (yes/no): '
        return unless cli_input.gets&.strip&.downcase == 'yes'

        Legion::MCP::Observer.reset!
        cli_output.puts 'Observation data cleared.'
      end

      desc 'embeddings', 'Show MCP tool embedding index status'
      def embeddings
        require 'legion/mcp/embedding_index'
        data = {
          index_size: Legion::MCP::EmbeddingIndex.size,
          coverage:   Legion::MCP::EmbeddingIndex.coverage,
          populated:  Legion::MCP::EmbeddingIndex.populated?
        }

        if options['json']
          cli_output.puts ::JSON.pretty_generate(data.transform_keys(&:to_s))
          return
        end

        cli_output.puts 'MCP Embedding Index'
        cli_output.puts '=' * 40
        cli_output.puts "Index Size: #{data[:index_size]}"
        cli_output.puts "Coverage:   #{(data[:coverage] * 100).round(1)}%"
        cli_output.puts "Populated:  #{data[:populated]}"
      end

      private

      def serialize_stats(data)
        {
          total_calls:  data[:total_calls],
          tool_count:   data[:tool_count],
          failure_rate: data[:failure_rate],
          since:        data[:since]&.iso8601,
          top_tools:    data[:top_tools].map { |t| t.transform_keys(&:to_s) }
        }
      end

      def serialize_call(call)
        call.transform_keys(&:to_s).tap do |c|
          c['timestamp'] = c['timestamp']&.iso8601 if c['timestamp']
        end
      end
    end
  end
end
