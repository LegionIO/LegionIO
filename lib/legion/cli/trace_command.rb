# frozen_string_literal: true

require 'legion/cli/command'
require 'legion/cli/output'
require 'legion/cli/connection'

module Legion
  module CLI
    class TraceCommand < Legion::CLI::Command
      namespace 'trace'

      def self.exit_on_failure?
        true
      end

      class_option :json,       type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color,   type: :boolean, default: false, desc: 'Disable color output'
      class_option :verbose,    type: :boolean, default: false, aliases: ['-V'], desc: 'Verbose logging'
      class_option :config_dir, type: :string,                  desc: 'Config directory path'

      desc 'search QUERY', 'Search traces with natural language'
      option :limit, type: :numeric, default: 50, desc: 'Max results to return'
      def search(*query_parts)
        return unless setup_connection

        require 'legion/trace_search'
        query = query_parts.join(' ')
        out = formatter

        out.header('Trace Search')
        cli_output.puts "  Query: #{query}"
        out.spacer

        result = Legion::TraceSearch.search(query, limit: options[:limit])
        if result[:error]
          out.error("Search failed: #{result[:error]}")
          return
        end

        if options[:json]
          out.json(result)
          return
        end

        display_results(out, result)
      ensure
        Legion::CLI::Connection.shutdown
      end

      desc 'summarize QUERY', 'Show aggregate statistics for matching traces'
      def summarize(*query_parts)
        return unless setup_connection

        require 'legion/trace_search'
        query = query_parts.join(' ')
        out = formatter

        out.header('Trace Summary')
        cli_output.puts "  Query: #{query}"
        out.spacer

        result = Legion::TraceSearch.summarize(query)
        if result[:error]
          out.error("Summary failed: #{result[:error]}")
          return
        end

        if options[:json]
          out.json(result)
          return
        end

        display_summary(out, result)
      ensure
        Legion::CLI::Connection.shutdown
      end

      default_task :search

      no_commands do
        def setup_connection
          Legion::CLI::Connection.config_dir = options[:config_dir] if options[:config_dir]
          Legion::CLI::Connection.log_level  = options[:verbose] ? 'debug' : 'error'
          Legion::CLI::Connection.ensure_llm
          Legion::CLI::Connection.ensure_data
          true
        rescue CLI::Error => e
          formatter.error("Setup failed: #{e.message}")
          false
        end

        private

        def display_results(out, result)
          total = result[:total] || result[:count] || 0
          shown = result[:results]&.size || 0
          truncated = result[:truncated] ? ' (truncated)' : ''

          out.success("#{shown} of #{total} results#{truncated}")

          if result[:filter]
            cli_output.puts "  Filter: #{result[:filter].inspect}"
            out.spacer
          end

          return cli_output.puts('  No results found.') if result[:results].nil? || result[:results].empty?

          result[:results].each_with_index do |row, idx|
            display_row(out, row, idx)
          end
        end

        def display_summary(out, result)
          out.detail({
                       'Total Records'    => result[:total_records].to_s,
                       'Total Tokens In'  => result[:total_tokens_in].to_s,
                       'Total Tokens Out' => result[:total_tokens_out].to_s,
                       'Total Cost'       => format('$%.4f', result[:total_cost]),
                       'Avg Latency'      => "#{result[:avg_latency_ms]}ms",
                       'Max Latency'      => "#{result[:max_latency_ms]}ms"
                     })

          if result[:time_range][:from]
            out.spacer
            cli_output.puts "  Time range: #{result[:time_range][:from]} to #{result[:time_range][:to]}"
          end

          if result[:status_counts].any?
            out.spacer
            out.header('Status Breakdown')
            result[:status_counts].each { |status, count| cli_output.puts "  #{status}: #{count}" }
          end

          if result[:top_extensions].any?
            out.spacer
            out.header('Top Extensions')
            result[:top_extensions].each { |e| cli_output.puts "  #{e[:name]}: #{e[:count]}" }
          end

          return unless result[:top_workers].any?

          out.spacer
          out.header('Top Workers')
          result[:top_workers].each { |w| cli_output.puts "  #{w[:id]}: #{w[:count]}" }
        end

        def display_row(out, row, idx)
          ts = row[:created_at]&.strftime('%Y-%m-%d %H:%M:%S') || '?'
          ext = row[:extension] || '?'
          func = row[:runner_function] || '?'
          status = row[:status] || '?'
          cost = format('$%.4f', row[:cost_usd] || 0)
          tokens = "#{row[:tokens_in] || 0}in/#{row[:tokens_out] || 0}out"
          wall = row[:wall_clock_ms] ? "#{row[:wall_clock_ms]}ms" : nil

          line = "  #{idx + 1}. [#{ts}] #{ext}.#{func}"
          cli_output.puts line
          detail = "     status: #{status} | cost: #{cost} | tokens: #{tokens}"
          detail += " | #{wall}" if wall
          detail += " | worker: #{row[:worker_id]}" if row[:worker_id]
          cli_output.puts out.colorize(detail, status == 'success' ? :success : :warn)
        end
      end
    end
  end
end
