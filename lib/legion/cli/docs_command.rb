# frozen_string_literal: true

require 'legion/cli/command'
require 'legion/cli/output'
require 'legion/python'

module Legion
  module CLI
    class Docs < Legion::CLI::Command
      namespace :docs

      def self.exit_on_failure?
        true
      end

      class_option :json,     type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color, type: :boolean, default: false, desc: 'Disable color output'

      desc 'generate', 'Generate static documentation site'
      option :output, type: :string, default: 'docs/site', desc: 'Output directory'
      def generate
        out = formatter
        require 'legion/docs/site_generator'

        out.header('Generating documentation site...') unless options[:json]
        stats = Legion::Docs::SiteGenerator.new(output_dir: options[:output]).generate

        if options[:json]
          out.json(stats)
        else
          out.success("Documentation generated in #{stats[:output]}")
          cli_output.puts "  #{out.colorize("#{stats[:pages]} pages", :accent)} written"
          cli_output.puts "  #{out.colorize("#{stats[:sections]} guide sections", :label)} converted"
        end
      end

      desc 'serve', 'Preview documentation site locally'
      option :port, type: :numeric, default: 4000, desc: 'Port to listen on'
      option :dir,  type: :string,  default: 'docs/site', desc: 'Directory to serve'
      def serve
        out = formatter
        dir  = options[:dir]
        port = options[:port]

        unless Dir.exist?(dir)
          out.warn("Directory #{dir} does not exist. Run 'legion docs generate' first.")
          return
        end

        out.header('Documentation preview')
        cli_output.puts "  Open http://localhost:#{port}/ in your browser"
        cli_output.puts "  Serving files from: #{File.expand_path(dir)}"
        cli_output.puts ''
        cli_output.puts "  To start: #{Legion::Python.interpreter} -m http.server #{port} --directory #{dir}"
        cli_output.puts '  Press Ctrl+C to stop'
      end
    end
  end
end
