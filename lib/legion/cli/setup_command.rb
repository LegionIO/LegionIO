# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'open3'
require 'legion/cli/command'
require 'rbconfig'
require 'legion/cli/output'
require 'legion/python'

module Legion
  module CLI
    class Setup < Legion::CLI::Command
      namespace 'setup'

      def self.exit_on_failure?
        true
      end

      class_option :json,     type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color, type: :boolean, default: false, desc: 'Disable color output'
      class_option :force,    type: :boolean, default: false, desc: 'Overwrite existing config'

      LEGION_MCP_ENTRY = {
        'command' => 'legionio',
        'args'    => %w[mcp stdio]
      }.freeze

      PACKS = {
        agentic:   {
          description: 'Cognitive stack: agentic domains, AI providers, and coordination',
          gems:        %w[
            legion-apollo legion-gaia legion-llm legion-mcp legion-rbac
            lex-acp lex-adapter lex-agentic-affect lex-agentic-attention
            lex-agentic-defense lex-agentic-executive lex-agentic-homeostasis
            lex-agentic-imagination lex-agentic-inference lex-agentic-integration
            lex-agentic-language lex-agentic-learning lex-agentic-memory
            lex-agentic-self lex-agentic-social lex-apollo lex-coldstart
            lex-conditioner lex-detect lex-extinction lex-kerberos lex-knowledge
            lex-llm lex-llm-anthropic lex-llm-azure-foundry lex-llm-bedrock
            lex-llm-gemini lex-llm-mlx lex-llm-ollama lex-llm-openai
            lex-llm-vertex lex-llm-vllm lex-metering lex-mesh
            lex-microsoft_teams lex-mind-growth lex-node lex-privatecore
            lex-synapse lex-telemetry lex-tick
          ]
        },
        llm:       {
          description: 'LLM routing and provider integration (no cognitive stack)',
          gems:        %w[
            legion-llm legion-mcp lex-llm lex-llm-anthropic lex-llm-azure-foundry
            lex-llm-bedrock lex-llm-gemini lex-llm-mlx
            lex-llm-ollama lex-llm-openai lex-llm-vertex lex-llm-vllm
          ]
        },
        gaia:      {
          description: 'Cognitive coordination engine + agentic extensions (GAIA stack)',
          gems:        %w[
            legion-gaia
            lex-agentic-affect lex-agentic-attention lex-agentic-defense
            lex-agentic-executive lex-agentic-homeostasis lex-agentic-inference
            lex-agentic-integration lex-agentic-language lex-agentic-learning
            lex-agentic-memory lex-agentic-self lex-agentic-social
            lex-synapse lex-mind-growth lex-tick
          ]
        },
        identity:  {
          description: 'Identity and access management (RBAC + identity providers)',
          gems:        %w[
            legion-rbac lex-identity-entra lex-identity-kerberos lex-identity-system lex-kerberos
          ]
        },
        developer: {
          description: 'Developer tooling and CI/CD integrations',
          gems:        %w[
            lex-developer lex-dynatrace lex-eval lex-exec lex-github
            lex-http lex-jfrog lex-skill-superpowers lex-ssh
          ]
        },
        channels:  {
          description: 'Channel adapters for chat platforms',
          gems:        %w[lex-slack lex-microsoft_teams]
        }
      }.freeze

      PYTHON_PACKAGES = Legion::Python::PACKAGES
      PYTHON_VENV_DIR = Legion::Python::VENV_DIR
      PYTHON_MARKER   = Legion::Python::MARKER

      SKILL_CONTENT = <<~MARKDOWN
        ---
        name: legion
        description: Orchestrate LegionIO extensions and agents
        ---

        You have access to LegionIO MCP tools. When the user asks you to work with Legion:

        1. Use `legion.discover_tools` to find relevant capabilities
        2. Use `legion.do_action` for natural language task routing
        3. Use `legion.run_task` to execute specific extension functions
        4. Use `legion.list_peers` and `legion.ask_peer` for agent coordination
        5. Present results as a consolidated summary
      MARKDOWN

      desc 'claude-code', 'Install Legion MCP server and slash command skill for Claude Code'
      def claude_code
        out = formatter
        installed = []

        install_claude_mcp(installed)
        install_claude_skill(installed)
        install_claude_hooks(installed)

        if options[:json]
          out.json(platform: 'claude-code', installed: installed)
        else
          out.spacer
          out.success("Legion configured for Claude Code (#{installed.size} item(s))")
          out.spacer
          cli_output.puts "  Run '/legion' in Claude Code to use your LegionIO tools."
        end
      end

      desc 'cursor', 'Install Legion MCP server config for Cursor'
      def cursor
        out = formatter
        path = File.join(Dir.pwd, '.cursor', 'mcp.json')
        installed = []

        write_mcp_servers_json(nil, path, installed)

        if options[:json]
          out.json(platform: 'cursor', installed: installed)
        else
          out.spacer
          out.success("Legion configured for Cursor (#{installed.size} item(s))")
          out.spacer
          cli_output.puts "  MCP config written to: #{path}"
        end
      end

      desc 'vscode', 'Install Legion MCP server config for VS Code'
      def vscode
        out = formatter
        path = File.join(Dir.pwd, '.vscode', 'mcp.json')
        installed = []

        write_vscode_mcp_json(nil, path, installed)

        if options[:json]
          out.json(platform: 'vscode', installed: installed)
        else
          out.spacer
          out.success("Legion configured for VS Code (#{installed.size} item(s))")
          out.spacer
          cli_output.puts "  MCP config written to: #{path}"
        end
      end

      desc 'proxy-mode', 'Configure Codex CLI and Claude Code to use LegionIO as a local API proxy'
      option :port, type: :numeric, default: 4567, desc: 'LegionIO API port'
      option :host, type: :string, default: 'localhost', desc: 'LegionIO API host'
      def proxy_mode
        out = formatter
        base_url = "http://#{options[:host]}:#{options[:port]}/v1"
        written = []
        skipped = []

        llm_installed, = partition_gems(PACKS[:llm][:gems])
        out.warn('LLM pack not installed. Run: legionio setup llm') if llm_installed.empty? && !options[:json]

        write_codex_config(base_url, written, skipped)
        # write_claude_code_proxy_config(base_url, written, skipped) # too destructive for enterprise users
        write_zsh_legionio(base_url, written, skipped)
        write_pack_marker(:'proxy-mode')

        if options[:json]
          out.json(written: written, skipped: skipped, base_url: base_url, profile: 'legionio')
        else
          out.spacer
          out.success("LegionIO proxy mode configured (#{written.size} written, #{skipped.size} skipped)")
          written.each { |f| cli_output.puts "  Written:  #{f}" }
          skipped.each { |f| cli_output.puts "  Skipped (already exists, use --force to overwrite): #{f}" }
          out.spacer
          cli_output.puts "  LegionIO API: #{base_url.sub('/v1', '')}"
          cli_output.puts '  Codex CLI:    codex --profile legionio'
          cli_output.puts '  Claude Code:  set ANTHROPIC_BASE_URL in your shell or ~/.claude/settings.json'
          if written.any? { |f| f.end_with?('.zsh_legionio') }
            out.spacer
            cli_output.puts '  To activate shell functions in this session, run:'
            cli_output.puts '    source ~/.zsh_legionio'
          end
          out.spacer
        end
      end
      map 'proxy' => :proxy_mode

      desc 'agentic', 'Install full cognitive stack (GAIA + LLM + Apollo + all agentic extensions)'
      option :dry_run, type: :boolean, default: false, desc: 'Show what would be installed without installing'
      def agentic
        install_pack(:agentic)
      end
      map 'give-me-all-the-brains' => :agentic
      map 'brains' => :agentic

      desc 'llm', 'Install LLM routing and provider integration'
      option :dry_run, type: :boolean, default: false, desc: 'Show what would be installed without installing'
      def llm
        install_pack(:llm)
      end

      desc 'gaia', 'Install cognitive coordination engine and agentic extensions (GAIA stack)'
      option :dry_run, type: :boolean, default: false, desc: 'Show what would be installed without installing'
      def gaia
        install_pack(:gaia)
      end

      desc 'identity', 'Install identity and access management (RBAC + identity providers)'
      option :dry_run, type: :boolean, default: false, desc: 'Show what would be installed without installing'
      def identity
        install_pack(:identity)
      end

      desc 'channels', 'Install channel adapters (Slack, Teams)'
      option :dry_run, type: :boolean, default: false, desc: 'Show what would be installed without installing'
      def channels
        install_pack(:channels)
      end

      desc 'fleet', 'Install and wire the Fleet Pipeline (two-phase: install gems + seed relationships)'
      option :phase, type: :numeric, desc: 'Run only phase 1 (install) or 2 (wire)'
      option :dry_run, type: :boolean, default: false, desc: 'Show what would be installed'
      def fleet
        require 'legion/cli/fleet_setup'
        setup = Legion::CLI::FleetSetup.new(formatter: formatter, options: options)

        if options[:dry_run]
          gems = Legion::CLI::FleetSetup.fleet_gems
          installed, missing = gems.partition { |g| Gem::Specification.find_by_name(g) rescue nil } # rubocop:disable Style/RescueModifier
          if options[:json]
            formatter.json(to_install: missing, already_installed: installed)
          else
            formatter.header('Fleet Setup (dry run)')
            missing.each { |g| cli_output.puts "  install  #{g}" }
            installed.each { |g| cli_output.puts "  skip     #{g} (already installed)" }
          end
          return
        end

        case options[:phase]
        when 1
          result = setup.phase1_install
        when 2
          Connection.ensure_data
          result = setup.phase2_wire
          Connection.shutdown
        else
          result = setup.phase1_install
          if result[:success]
            formatter.spacer unless options[:json]
            formatter.warn('Phase 2 requires LegionIO restart to register extensions.') unless options[:json]
            formatter.warn('Run: legionio start && legionio setup fleet --phase 2') unless options[:json]
          end
        end

        formatter.json(result) if options[:json]
      rescue SystemExit
        raise
      rescue StandardError => e
        formatter.error("Fleet setup failed: #{e.message}")
        raise SystemExit, 1
      end

      desc 'python', 'Set up Legion Python environment (venv + document/data packages)'
      option :packages, type: :array,   default: [],    banner: 'PKG [PKG...]', desc: 'Additional pip packages to install'
      option :rebuild,  type: :boolean, default: false, desc: 'Destroy and recreate the venv from scratch'
      def python
        out = formatter
        results = []

        python3 = find_python3
        unless python3
          out.error('python3 not found. Install it with: brew install python')
          exit 1
        end

        if options[:rebuild] && Dir.exist?(PYTHON_VENV_DIR)
          out.header("Rebuilding Python venv at #{PYTHON_VENV_DIR}") unless options[:json]
          FileUtils.rm_rf(PYTHON_VENV_DIR)
        end

        unless File.exist?("#{PYTHON_VENV_DIR}/pyvenv.cfg")
          out.header("Creating Python venv at #{PYTHON_VENV_DIR}") unless options[:json]
          FileUtils.mkdir_p(File.dirname(PYTHON_VENV_DIR))
          unless system(python3, '-m', 'venv', PYTHON_VENV_DIR)
            out.error('Failed to create Python venv')
            exit 1
          end
          results << { action: 'created_venv', path: PYTHON_VENV_DIR }
        end

        pip = "#{PYTHON_VENV_DIR}/bin/pip"
        unless File.executable?(pip)
          out.error("pip not found at #{pip} — try: legionio setup python --rebuild")
          exit 1
        end

        packages = PYTHON_PACKAGES + Array(options[:packages])
        packages.uniq!

        failed = false
        packages.each do |pkg|
          cli_output.puts "  Installing #{pkg}..." unless options[:json]
          output, status = Open3.capture2e(pip, 'install', '--quiet', '--upgrade', pkg)
          if status.success?
            out.success("  #{pkg}") unless options[:json]
            results << { package: pkg, status: 'installed' }
          else
            failed = true
            out.error("  #{pkg} failed") unless options[:json]
            results << { package: pkg, status: 'failed', error: output.strip.lines.last&.strip }
          end
        end

        write_python_marker(python3, packages)
        write_pack_marker(:python)

        if options[:json]
          out.json(venv: PYTHON_VENV_DIR, python: python_version(python3), results: results)
        else
          out.spacer
          out.success("Python environment ready: #{PYTHON_VENV_DIR}/bin/python3")
          out.spacer
          cli_output.puts "  Interpreter:    #{PYTHON_VENV_DIR}/bin/python3"
          cli_output.puts '  Env var:        $LEGION_PYTHON'
          cli_output.puts '  Add packages:   legionio setup python --packages <name> [<name>...]'
          cli_output.puts '  Rebuild venv:   legionio setup python --rebuild'
        end

        exit 1 if failed
      end

      desc 'packs', 'Show installed feature packs and available gems'
      def packs
        out = formatter
        pack_statuses = PACKS.map do |name, pack|
          installed, missing = partition_gems(pack[:gems])
          { name: name, description: pack[:description],
            installed: installed.map { |g| { name: g, version: gem_version(g) } },
            missing: missing }
        end

        python_status  = { name: :python, description: 'Python venv + document/data packages',
                           installed: File.exist?(PYTHON_MARKER), missing: [] }
        proxy_status   = { name: :'proxy-mode', description: 'Codex CLI + shell helper functions for LegionIO proxy',
                           installed: File.exist?(File.expand_path('~/.legionio/.packs/proxy-mode')), missing: [] }

        if options[:json]
          out.json(packs:      pack_statuses,
                   python:     python_status.slice(:name, :description, :installed),
                   proxy_mode: proxy_status.slice(:name, :description, :installed))
        else
          out.header('Feature Packs')
          out.spacer
          pack_statuses.each do |ps|
            all_installed = ps[:missing].empty?
            icon = all_installed ? out.colorize('installed', :success) : out.colorize('not installed', :muted)
            cli_output.puts "  #{out.colorize(ps[:name].to_s.ljust(12), :label)} #{icon}  #{ps[:description]}"
            ps[:installed].each do |g|
              cli_output.puts "    #{out.colorize(g[:name], :success)} #{g[:version]}"
            end
            ps[:missing].each do |g|
              cli_output.puts "    #{out.colorize(g, :muted)} (missing)"
            end
          end
          [python_status, proxy_status].each do |ps|
            icon = ps[:installed] ? out.colorize('installed', :success) : out.colorize('not installed', :muted)
            cli_output.puts "  #{out.colorize(ps[:name].to_s.ljust(12), :label)} #{icon}  #{ps[:description]}"
          end
          out.spacer
        end
      end

      desc 'status', 'Show which platforms have Legion MCP configured'
      def status
        out = formatter
        platforms = check_all_platforms

        if options[:json]
          out.json(platforms: platforms)
        else
          out.header('Legion MCP Setup Status')
          out.spacer
          platforms.each do |p|
            icon = p[:configured] ? out.colorize('configured', :success) : out.colorize('not configured', :muted)
            cli_output.puts "  #{out.colorize(p[:name].ljust(16), :label)} #{icon}"
            cli_output.puts "    #{out.colorize(p[:path], :muted)}" if p[:path]
          end
          out.spacer
          configured_count = platforms.count { |p| p[:configured] }
          cli_output.puts "  #{configured_count} of #{platforms.size} platform(s) configured"
        end
      end

      no_commands do
        private

        # -----------------------------------------------------------------------
        # Python helpers
        # -----------------------------------------------------------------------

        def find_python3
          Legion::Python.find_system_python3
        end

        def python_version(python3)
          output, = Open3.capture2e(python3, '--version')
          output.strip
        rescue StandardError => e
          Legion::Logging.warn("SetupCommand#python_version: #{e.message}") if defined?(Legion::Logging)
          'unknown'
        end

        def write_python_marker(python3, packages)
          FileUtils.mkdir_p(File.dirname(PYTHON_MARKER))
          File.write(PYTHON_MARKER, ::JSON.pretty_generate(
                                      venv:       PYTHON_VENV_DIR,
                                      python:     python_version(python3),
                                      packages:   packages,
                                      updated_at: Time.now.utc.strftime('%Y-%m-%dT%H:%M:%SZ')
                                    ))
        rescue Errno::EPERM, Errno::EACCES, Errno::ENOENT => e
          Legion::Logging.warn("SetupCommand#write_python_marker: #{e.message}") if defined?(Legion::Logging)
        end

        # -----------------------------------------------------------------------
        # Pack helpers
        # -----------------------------------------------------------------------

        def install_pack(pack_name)
          pack = PACKS[pack_name]
          installed, missing = partition_gems(pack[:gems])

          if missing.empty?
            write_pack_marker(pack_name)
            return report_already_installed(pack_name, installed)
          end
          return report_dry_run(pack_name, installed, missing) if options[:dry_run]

          execute_pack_install(pack_name, installed, missing)
        end

        def report_already_installed(pack_name, installed)
          out = formatter
          if options[:json]
            out.json(pack: pack_name, status: 'already_installed',
                     gems: installed.map { |g| { name: g, version: gem_version(g) } })
          else
            out.success("#{pack_name} pack already installed")
            installed.each { |g| cli_output.puts "  #{g} #{gem_version(g)}" }
          end
        end

        def report_dry_run(pack_name, installed, missing)
          out = formatter
          if options[:json]
            out.json(pack: pack_name, status: 'dry_run', to_install: missing,
                     already_installed: installed.map { |g| { name: g, version: gem_version(g) } })
          else
            out.header("#{pack_name} pack (dry run)")
            missing.each { |g| cli_output.puts "  #{out.colorize('install', :accent)} #{g}" }
            installed.each { |g| cli_output.puts "  #{out.colorize('skip', :muted)} #{g} #{gem_version(g)} (already installed)" }
          end
        end

        def execute_pack_install(pack_name, installed, missing)
          out = formatter
          out.header("Installing #{pack_name} pack") unless options[:json]
          gem_bin = File.join(RbConfig::CONFIG['bindir'], 'gem')
          results = missing.map { |g| install_gem(g, gem_bin, out) }

          Gem::Specification.reset
          successes, failures = results.partition { |r| r[:status] == 'installed' }

          if options[:json]
            out.json(pack: pack_name, installed: successes, failed: failures,
                     already_present: installed.map { |g| { name: g, version: gem_version(g) } })
          else
            out.spacer
            if failures.empty?
              write_pack_marker(pack_name)
              out.success("#{pack_name} pack installed (#{successes.size} gem(s))")
              suggest_next_steps(out, pack_name)
            else
              out.error("#{failures.size} gem(s) failed to install")
              failures.each { |f| cli_output.puts "  #{f[:name]}: #{f[:error]}" }
            end
          end
        end

        def partition_gems(gem_names)
          installed = []
          missing = []
          gem_names.each do |name|
            Gem::Specification.find_by_name(name)
            installed << name
          rescue Gem::MissingSpecError
            missing << name
          end
          [installed, missing]
        end

        def gem_version(name)
          Gem::Specification.find_by_name(name).version.to_s
        rescue Gem::MissingSpecError
          nil
        end

        def install_gem(name, gem_bin, out)
          cli_output.puts "  Installing #{name}..." unless options[:json]
          output, status = Open3.capture2e(gem_bin, 'install', name, '--no-document', '--source', 'https://rubygems.org/')
          if status.success?
            out.success("  #{name} installed") unless options[:json]
            { name: name, status: 'installed' }
          else
            out.error("  #{name} failed") unless options[:json]
            { name: name, status: 'failed', error: output.strip.lines.last&.strip }
          end
        end

        def write_pack_marker(pack_name)
          marker_dir = File.expand_path('~/.legionio/.packs')
          FileUtils.mkdir_p(marker_dir)
          marker = File.join(marker_dir, pack_name.to_s)
          File.write(marker, '') unless File.exist?(marker)
          update_packs_setting(pack_name)
        rescue StandardError => e
          Legion::Logging.warn("Could not write pack marker: #{e.message}") if defined?(Legion::Logging)
        end

        def update_packs_setting(pack_name)
          settings_file = File.expand_path('~/.legionio/settings/packs.json')
          data = if File.exist?(settings_file)
                   ::JSON.parse(File.read(settings_file))
                 else
                   {}
                 end
          packs = Array(data['packs'])
          packs << pack_name.to_s unless packs.include?(pack_name.to_s)
          data['packs'] = packs.sort
          FileUtils.mkdir_p(File.dirname(settings_file))
          File.write(settings_file, ::JSON.pretty_generate(data))
        rescue ::JSON::ParserError
          data = { 'packs' => [pack_name.to_s] }
          File.write(settings_file, ::JSON.pretty_generate(data))
        rescue StandardError => e
          Legion::Logging.warn("Could not update packs setting: #{e.message}") if defined?(Legion::Logging)
        end

        def suggest_next_steps(out, pack_name)
          out.spacer
          case pack_name
          when :agentic
            cli_output.puts '  Next steps:'
            cli_output.puts '    legion start          # full daemon with cognitive stack'
            cli_output.puts '    legion start --lite   # single-process, no external services'
            cli_output.puts '    legion chat           # interactive AI conversation'
          when :llm
            cli_output.puts '  Next steps:'
            cli_output.puts '    legion chat           # interactive AI conversation'
            cli_output.puts '    legion llm status     # check provider connectivity'
          when :gaia
            cli_output.puts '  Next steps:'
            cli_output.puts '    legion start          # start daemon with cognitive stack'
            cli_output.puts '    legion start --lite   # single-process, no external services'
          when :identity
            cli_output.puts '  Next steps:'
            cli_output.puts '    Configure RBAC in settings: {"rbac": {"enabled": true}}'
            cli_output.puts '    legion start          # start daemon with identity services'
          when :channels
            cli_output.puts '  Next steps:'
            cli_output.puts '    Configure channels in settings: {"gaia": {"channels": {"slack": {"enabled": true}}}}'
          end
        end

        # -----------------------------------------------------------------------
        # MCP / editor platform helpers
        # -----------------------------------------------------------------------

        def install_claude_mcp(installed)
          settings_path = File.expand_path('~/.claude/settings.json')
          existing = load_json_file(settings_path)
          servers  = existing['mcpServers'] || {}

          if servers.key?('legion') && !options[:force]
            cli_output.puts '  Claude Code MCP entry already present (use --force to overwrite)' unless options[:json]
            return
          end

          servers['legion'] = LEGION_MCP_ENTRY
          existing['mcpServers'] = servers

          write_json_file(settings_path, existing)
          installed << settings_path
          cli_output.puts "  Wrote MCP server entry to #{settings_path}" unless options[:json]
        end

        def install_claude_skill(installed)
          skill_path = File.expand_path('~/.claude/commands/legion.md')

          if File.exist?(skill_path) && !options[:force]
            cli_output.puts '  Claude Code skill already present (use --force to overwrite)' unless options[:json]
            return
          end

          FileUtils.mkdir_p(File.dirname(skill_path))
          File.write(skill_path, SKILL_CONTENT)
          installed << skill_path
          cli_output.puts "  Wrote slash command skill to #{skill_path}" unless options[:json]
        end

        def install_claude_hooks(installed)
          settings_path = File.expand_path('~/.claude/settings.json')
          existing = load_json_file(settings_path)

          hooks = existing['hooks'] || {}

          has_commit     = Array(hooks['PostToolUse']).any? { |h| hook_commands(h).any? { |c| c.include?('knowledge capture commit') } }
          has_transcript = Array(hooks['Stop']).any? { |h| hook_commands(h).any? { |c| c.include?('knowledge capture transcript') } }
          if has_commit && has_transcript && !options[:force]
            cli_output.puts '  Write-back hooks already present (use --force to overwrite)' unless options[:json]
            return
          end

          hooks['PostToolUse'] ||= []
          hooks['Stop'] ||= []

          unless has_commit
            hooks['PostToolUse'] << {
              'matcher' => 'Bash',
              'hooks'   => [{ 'type' => 'command', 'command' => 'legionio knowledge capture commit', 'timeout' => 10_000 }]
            }
          end

          unless has_transcript
            hooks['Stop'] << {
              'matcher' => '',
              'hooks'   => [{ 'type' => 'command', 'command' => 'legionio knowledge capture transcript', 'timeout' => 30_000 }]
            }
          end

          existing['hooks'] = hooks
          write_json_file(settings_path, existing)
          installed << 'hooks'
          cli_output.puts '  Installed write-back hooks for knowledge capture' unless options[:json]
        end

        def hook_commands(hook_entry)
          # Support both old format (command at top level) and new format (hooks array)
          cmds = Array(hook_entry['hooks']).filter_map { |h| h['command'] }
          cmds << hook_entry['command'] if hook_entry['command']
          cmds
        end

        def write_mcp_servers_json(_out, path, installed)
          existing = load_json_file(path)
          servers  = existing['mcpServers'] || {}

          if servers.key?('legion') && !options[:force]
            cli_output.puts "  Legion entry already present in #{path} (use --force to overwrite)" unless options[:json]
            return
          end

          servers['legion'] = LEGION_MCP_ENTRY
          existing['mcpServers'] = servers

          write_json_file(path, existing)
          installed << path
          cli_output.puts "  Wrote MCP config to #{path}" unless options[:json]
        end

        def write_vscode_mcp_json(_out, path, installed)
          existing = load_json_file(path)
          servers  = existing['servers'] || {}

          if servers.key?('legion') && !options[:force]
            cli_output.puts "  Legion entry already present in #{path} (use --force to overwrite)" unless options[:json]
            return
          end

          servers['legion'] = {
            'type'    => 'stdio',
            'command' => 'legionio',
            'args'    => %w[mcp stdio]
          }
          existing['servers'] = servers

          write_json_file(path, existing)
          installed << path
          cli_output.puts "  Wrote MCP config to #{path}" unless options[:json]
        end

        def load_json_file(path)
          return {} unless File.exist?(path)

          ::JSON.parse(File.read(path))
        rescue ::JSON::ParserError => e
          Legion::Logging.warn("SetupCommand#load_json_file invalid JSON in #{path}: #{e.message}") if defined?(Legion::Logging)
          {}
        end

        def write_json_file(path, data)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, ::JSON.pretty_generate(data))
        end

        def check_all_platforms
          [
            check_claude_code,
            check_cursor,
            check_vscode
          ]
        end

        def check_claude_code
          path = File.expand_path('~/.claude/settings.json')
          configured = begin
            data = ::JSON.parse(File.read(path))
            data.dig('mcpServers', 'legion') ? true : false
          rescue StandardError => e
            Legion::Logging.debug("SetupCommand#check_claude_code failed: #{e.message}") if defined?(Legion::Logging)
            false
          end
          { name: 'Claude Code', path: path, configured: configured }
        end

        def check_cursor
          path = File.join(Dir.pwd, '.cursor', 'mcp.json')
          configured = begin
            data = ::JSON.parse(File.read(path))
            data.dig('mcpServers', 'legion') ? true : false
          rescue StandardError => e
            Legion::Logging.debug("SetupCommand#check_cursor failed: #{e.message}") if defined?(Legion::Logging)
            false
          end
          { name: 'Cursor', path: path, configured: configured }
        end

        def check_vscode
          path = File.join(Dir.pwd, '.vscode', 'mcp.json')
          configured = begin
            data = ::JSON.parse(File.read(path))
            data.dig('servers', 'legion') ? true : false
          rescue StandardError => e
            Legion::Logging.debug("SetupCommand#check_vscode failed: #{e.message}") if defined?(Legion::Logging)
            false
          end
          { name: 'VS Code', path: path, configured: configured }
        end

        def write_codex_config(base_url, written, skipped)
          codex_dir = File.expand_path('~/.codex')
          FileUtils.mkdir_p(codex_dir)

          write_codex_profile(codex_dir, base_url, written, skipped)
          write_codex_catalog(codex_dir, written, skipped)
          write_codex_main_config(codex_dir, base_url, written, skipped)
        end

        def write_codex_profile(codex_dir, base_url, written, skipped)
          profile_path = File.join(codex_dir, 'legionio.config.toml')

          if File.exist?(profile_path) && !options[:force]
            skipped << profile_path
            return
          end

          catalog_path = File.join(codex_dir, 'legionio-catalog.json')
          content = <<~TOML
            model = "legionio"
            model_provider = "legionio"
            model_catalog_json = "#{catalog_path}"

            [model_providers.legionio]
            name = "LegionIO"
            api_key = "legion"
            base_url = "#{base_url}"
            wire_api = "responses"
          TOML

          File.write(profile_path, content)
          written << profile_path
        rescue StandardError => e
          raise Thor::Error, "Failed to write #{profile_path}: #{e.message}"
        end

        def write_codex_catalog(codex_dir, written, skipped)
          catalog_path = File.join(codex_dir, 'legionio-catalog.json')

          if File.exist?(catalog_path) && !options[:force]
            skipped << catalog_path
            return
          end

          catalog = {
            models: [
              {
                slug:           'legionio',
                display_name:   'LegionIO',
                context_window: 262_144,
                context_size:   262_144
              },
              {
                slug:           'auto',
                display_name:   'LegionIO (auto)',
                context_window: 262_144,
                context_size:   262_144
              }
            ]
          }

          File.write(catalog_path, ::JSON.pretty_generate(catalog))
          written << catalog_path
        rescue StandardError => e
          raise Thor::Error, "Failed to write #{catalog_path}: #{e.message}"
        end

        def write_codex_main_config(codex_dir, base_url, written, _skipped)
          config_path = File.join(codex_dir, 'config.toml')
          existing = File.exist?(config_path) ? File.read(config_path) : ''

          # Upsert [model_providers.legionio] block so the provider appears in the
          # model picker in both the CLI and the Codex Mac app.
          # No profile = line (removed by Codex). No model_catalog_json at top level
          # (Codex enforces a strict schema with required fields that breaks the app).
          provider_block = <<~TOML

            [model_providers.legionio]
            name = "LegionIO"
            api_key = "legion"
            base_url = "#{base_url}"
            wire_api = "responses"
          TOML

          updated = existing.dup

          # Only match uncommented [model_providers.legionio] section headers
          updated = if updated.match?(/^\[model_providers\.legionio\]/)
                      updated.gsub(
                        /^\[model_providers\.legionio\].*?(?=\n\[|\z)/m,
                        provider_block.lstrip
                      )
                    else
                      "#{updated.rstrip}\n#{provider_block}"
                    end

          File.write(config_path, updated)
          written << config_path
        rescue StandardError => e
          raise Thor::Error, "Failed to write #{config_path}: #{e.message}"
        end

        def write_zsh_legionio(base_url, written, _skipped)
          zshrc_path = File.expand_path('~/.zshrc')
          return unless File.exist?(zshrc_path)

          host_base = base_url.sub(%r{/v1$}, '')
          zsh_file  = File.expand_path('~/.zsh_legionio')

          content = <<~ZSH
            # LegionIO shell helpers — generated by `legionio setup proxy-mode`
            # Re-run to update; do not edit manually.

            claude-legionio() {
              export ANTHROPIC_BASE_URL=#{host_base}
              export ANTHROPIC_API_KEY=legion
              export ANTHROPIC_AUTH_TOKEN=
              export CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
              export CLAUDE_CODE_USE_BEDROCK=
              export AWS_PROFILE=
              export AWS_REGION=
              unset ANTHROPIC_DEFAULT_OPUS_MODEL
              unset ANTHROPIC_DEFAULT_SONNET_MODEL
              unset ANTHROPIC_DEFAULT_HAIKU_MODEL
              claude --model legionio "$@"
            }

            codex-legionio() {
              codex --profile legionio "$@"
            }
          ZSH

          File.write(zsh_file, content)
          written << zsh_file

          source_line = '[ -f ~/.zsh_legionio ] && source ~/.zsh_legionio'
          zshrc = File.read(zshrc_path)
          unless zshrc.include?(source_line)
            File.write(zshrc_path, "#{zshrc.rstrip}\n\n#{source_line}\n")
            written << zshrc_path
          end
        rescue StandardError => e
          raise Thor::Error, "Failed to write zsh config: #{e.message}"
        end

        def write_claude_code_proxy_config(base_url, written, skipped)
          claude_dir  = File.expand_path('~/.claude')
          claude_path = File.join(claude_dir, 'settings.json')

          existing = if File.exist?(claude_path)
                       begin
                         ::JSON.parse(File.read(claude_path))
                       rescue ::JSON::ParserError
                         {}
                       end
                     else
                       {}
                     end

          proxy_env = {
            'ANTHROPIC_BASE_URL'             => base_url.sub(%r{/v1$}, ''),
            'ANTHROPIC_API_KEY'              => 'legion',
            'ANTHROPIC_AUTH_TOKEN'           => 'legion',
            'ANTHROPIC_DEFAULT_OPUS_MODEL'   => 'legionio',
            'ANTHROPIC_DEFAULT_SONNET_MODEL' => 'legionio',
            'ANTHROPIC_DEFAULT_HAIKU_MODEL'  => 'legionio'
          }

          current_env = existing['env'] || {}

          already_set = proxy_env.all? { |k, v| current_env[k] == v }
          if already_set && !options[:force]
            skipped << claude_path
            return
          end

          merged = existing.merge('env' => current_env.merge(proxy_env))

          FileUtils.mkdir_p(claude_dir)
          File.write(claude_path, ::JSON.pretty_generate(merged))
          written << claude_path
        rescue StandardError => e
          raise Thor::Error, "Failed to write #{claude_path}: #{e.message}"
        end
      end
    end
  end
end
