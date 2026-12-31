# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging/helper'
require 'legion/cli/connection'
require 'thor'
require 'legion/cli/output'

module Legion
  module CLI
    class Chat < Thor
      include Legion::Logging::Helper

      def self.exit_on_failure?
        true
      end

      class_option :json,       type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color,   type: :boolean, default: false, desc: 'Disable color output'
      class_option :verbose,    type: :boolean, default: false, aliases: ['-V'], desc: 'Verbose logging'
      class_option :config_dir, type: :string,  desc: 'Config directory path'
      class_option :model,      type: :string,  aliases: ['-m'], desc: 'Model ID (e.g., claude-sonnet-4-6)'
      class_option :provider,   type: :string,  desc: 'LLM provider (bedrock, anthropic, openai, gemini, ollama)'
      class_option :system,       type: :string,  desc: 'System prompt override'
      class_option :auto_approve, type: :boolean, default: false, aliases: ['-y'],
                                  desc: 'Auto-approve all tool executions (skip confirmation prompts)'
      class_option :no_markdown,  type: :boolean, default: false,
                                  desc: 'Disable markdown rendering (raw output)'
      class_option :max_budget_usd, type: :numeric, desc: 'Maximum estimated cost in USD (stops when exceeded)'
      class_option :incognito, type: :boolean, default: false,
                               desc: 'Disable automatic local session history saving'
      class_option :identity_token_file, type: :string,
                                         desc: 'Read a human Legion JWT from an owner-only file for the configured daemon'
      class_option :continue, type: :boolean, default: false, aliases: ['-c'],
                              desc: 'Resume the most recent session'
      class_option :resume,         type: :string, desc: 'Resume a saved session by name'
      class_option :resume_latest,  type: :boolean, default: false,
                                    desc: 'Auto-resume most recent session regardless of CWD'
      class_option :fork,     type: :string, desc: 'Fork a saved session (load but save as new)'
      class_option :add_dir,  type: :array, default: [], desc: 'Additional directories to include in context'
      class_option :personality, type: :string, desc: 'Communication style (concise, verbose, educational)'
      class_option :worktree, type: :boolean, default: false, desc: 'Run in isolated git worktree'

      autoload :Session, 'legion/cli/chat/session'
      autoload :StatusIndicator, 'legion/cli/chat/status_indicator'

      desc 'interactive', 'Start interactive AI conversation'
      def interactive(**)
        out = formatter
        begin
          setup_chat_logger
          setup_connection

          chat_obj = create_chat(interactive: true)
          configure_permissions(:interactive)
          system_prompt = build_system_prompt
          @session = Legion::CLI::Chat::Session.new(
            chat: chat_obj, system_prompt: system_prompt,
            budget_usd: effective_budget
          )
          @indicator = Legion::CLI::Chat::StatusIndicator.new(@session) unless options[:json]

          restore_session(out: out) if options[:continue] || options[:resume] || options[:resume_latest] || options[:fork]
          load_memory_context
          load_custom_agents

          setup_notification_bridge
          setup_worktree(out) if options[:worktree]

          @last_active_at = Time.now

          log.info "session started incognito=#{incognito?}"
          out.banner(version: Legion::VERSION)
          puts
          puts out.dim("  Model: #{@session.model_id}")
          puts out.dim('  Type /help for commands, /quit to exit. End a line with \\ for multiline.')
          puts

          send_recovery_message(out: out) if @recovery_message
          repl_loop(out: out)
        rescue Interrupt => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Chat interrupted') do |failure|
            handle_exception(failure, level: :warn, operation: :interactive_chat, error_class: failure.error_class)
          end
          puts
          puts out.dim('Interrupted.')
          show_session_stats(out) if @session
        rescue Legion::CLI::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Interactive chat failed') do |failure|
            handle_exception(failure, level: :error, operation: :interactive_chat, error_class: failure.error_class)
          end
          out.error(e.message)
          raise SystemExit, 1
        ensure
          auto_save_session(out: out) if @session
          log.info('session ended')
          Legion::CLI::Connection.shutdown
        end
      end
      default_task :interactive

      desc 'prompt TEXT', 'Send a single prompt and exit (headless mode)'
      option :output_format, type: :string, default: 'text', desc: 'Output format: text, json'
      option :max_turns, type: :numeric, desc: 'Maximum tool-use turns (default: 10)'
      # Thor sends TEXT as a positional argument, including the ask shortcut.
      def prompt(text, **)
        send_prompt(text: text)
      end

      no_commands do
        def send_prompt(text:, **)
          out = formatter
          setup_connection

          text = combine_with_stdin(text)
          raise Legion::CLI::Error, 'No prompt text provided. Pass text as argument or pipe via stdin.' if text.empty?

          chat_obj = create_chat
          configure_permissions(:headless)
          system_prompt = build_system_prompt
          session = Legion::CLI::Chat::Session.new(
            chat: chat_obj, system_prompt: system_prompt,
            budget_usd: effective_budget
          )

          log.info "headless prompt length=#{text.length}"

          turn_tool_calls = []
          on_chunk = proc { |chunk| print chunk.content if chunk.content } unless options[:output_format] == 'json'
          response = session.send_message(
            message:        text,
            on_tool_call:   ->(tc) { turn_tool_calls << { name: tc.name, args: tc.arguments, result: nil } },
            on_tool_result: ->(tr) { turn_tool_calls.last[:result] = tr.to_s.lines.first(3).join.rstrip if turn_tool_calls.last },
            &on_chunk
          )

          log.info "headless complete tokens_in=#{session.stats[:input_tokens]} tokens_out=#{session.stats[:output_tokens]}"

          if options[:output_format] == 'json'
            out.json({
                       response: response.content,
                       model:    session.model_id,
                       stats:    session.stats
                     })
          else
            puts unless response.content&.end_with?("\n")
          end
        rescue Legion::CLI::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Chat request failed') do |failure|
            handle_exception(failure, level: :error, operation: :chat_prompt, error_class: failure.error_class)
          end
          out.error(e.message)
          raise SystemExit, 1
        rescue FrozenError
          raise
        rescue RuntimeError, SystemCallError, IOError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Chat prompt failed') do |failure|
            handle_exception(failure, level: :error, operation: :chat_prompt, error_class: failure.error_class)
          end
          out.error('Chat prompt failed')
          raise SystemExit, 1
        ensure
          Legion::CLI::Connection.shutdown
        end

        def chat_setting(*keys)
          Legion::Settings.dig(:chat, *keys)
        rescue StandardError => e
          Legion::Logging.debug("ChatCommand#chat_setting failed for #{keys.inspect}: #{e.message}")
          nil
        end

        def incognito?
          options[:incognito] || chat_setting(:incognito) == true
        end

        def effective_budget
          options[:max_budget_usd] || chat_setting(:max_budget_usd)
        end

        def effective_max_turns
          options[:max_turns] || chat_setting(:headless, :max_turns) || 10
        end

        def formatter
          @formatter ||= Output::Formatter.new(
            json:  options[:json],
            color: !options[:no_color]
          )
        end

        def setup_chat_logger
          require 'legion/cli/chat/chat_logger'
          ChatLogger.setup(level: options[:verbose] ? 'debug' : 'info')
        end

        def chat_log
          ChatLogger.logger
        end

        def setup_connection(**)
          Legion::CLI::Connection.config_dir = options[:config_dir] if options[:config_dir]
          Legion::CLI::Connection.log_level = options[:verbose] ? 'debug' : 'error'
          Legion::CLI::Connection.ensure_settings

          require 'legion/llm/settings'
          require 'legion/llm/call/daemon_client'
          return if Legion::LLM::Call::DaemonClient.available?

          raise CLI::Error,
                "LegionIO daemon is not running. Start it with: legionio start\n  " \
                'All LLM requests must route through the daemon.'
        end

        def setup_notification_bridge
          require 'legion/chat/notification_bridge'
          @notification_bridge = Legion::Chat::NotificationBridge.new
          @notification_bridge.start
        rescue LoadError => e
          Legion::Logging.debug("ChatCommand#setup_notification_bridge notification_bridge not available: #{e.message}")
          @notification_bridge = nil
        end

        def away?
          return false unless @last_active_at

          threshold = chat_setting(:away_summary_threshold_seconds) || 120
          Time.now - @last_active_at > threshold
        end

        def show_away_summary(out)
          return unless defined?(Legion::LLM) && Legion::LLM.respond_to?(:chat)

          messages = @session.chat.messages.last(30).select { |m| m.respond_to?(:role) }
          return if messages.length < 2

          summary_input = messages.map { |m| "#{m.role}: #{m.content.to_s[0..500]}" }.join("\n")
          idle_minutes = ((Time.now - @last_active_at) / 60).round(1)

          prompt = "You are a concise assistant. The user has been away for #{idle_minutes} minutes. " \
                   'In 1-3 sentences, summarize what happened in this conversation for a returning user. ' \
                   'Focus on: what task was in progress, what was accomplished, what needs attention next. ' \
                   "Skip status reports and commit recaps.\n\nRecent conversation:\n#{summary_input}"

          response = Legion::LLM.chat(
            message: prompt,
            caller:  { requested_by: { type: :system, identity: 'legion:internal:cli:away_summary' } }
          )

          text = if response.is_a?(Hash)
                   response[:response] || response[:content]
                 elsif response.respond_to?(:content)
                   response.content
                 else
                   response.to_s
                 end
          return if text.to_s.strip.empty?

          puts
          puts out.colorize("  [away #{idle_minutes}m] ", :gray) + text.strip
          puts
        rescue StandardError => e
          Legion::Logging.debug "away_summary failed: #{e.message}"
        end

        def display_pending_notifications
          return unless @notification_bridge

          notes = @notification_bridge.pending_notifications
          return if notes.empty?

          notes.each do |n|
            prefix = n[:priority] == :critical ? "\e[31m!\e[0m" : "\e[33m*\e[0m"
            puts "  #{prefix} #{n[:message]}"
          end
          puts
        end

        def render_response(text, out)
          markdown_enabled = if options[:no_markdown]
                               false
                             else
                               chat_setting(:markdown) != false
                             end
          return text unless markdown_enabled && out.color_enabled

          require 'legion/cli/chat/markdown_renderer'
          Chat::MarkdownRenderer.render(text, color: out.color_enabled)
        rescue LoadError => e
          Legion::Logging.debug("ChatCommand#render_response markdown_renderer not available: #{e.message}")
          text
        end

        def combine_with_stdin(text)
          return text if $stdin.tty?

          piped = $stdin.read
          return piped.strip if text.strip.empty?

          "#{text}\n\n#{piped}"
        end

        def configure_permissions(default)
          require 'legion/cli/chat/permissions'
          Chat::Permissions.mode = if options[:auto_approve]
                                     :auto_approve
                                   elsif (setting = chat_setting(:permissions))
                                     setting.to_sym
                                   else
                                     default
                                   end
        end

        def create_chat(interactive: false, **)
          require 'legion/cli/chat/daemon_chat'
          require 'legion/cli/chat/tool_registry'

          # Chat-specific model and provider overrides are optional. If both
          # are absent, the daemon selects its configured inference route.
          chat = Legion::CLI::Chat::DaemonChat.new(
            model:               options[:model] || Legion::Settings.dig(:chat, :model),
            provider:            (options[:provider] || Legion::Settings.dig(:chat, :provider))&.to_sym,
            identity_token_file: options[:identity_token_file]
          )
          tools = Legion::CLI::Chat::ToolRegistry.all_tools
          if interactive && $stdin.tty?
            index = tools.index(Legion::CLI::Chat::Tools::TriggerDream)
            tools[index] = Legion::CLI::Chat::Tools::TriggerDream.new(client: dream_client) if index
          end
          chat.with_tools(*tools)
          chat
        end

        def build_system_prompt
          return options[:system] if options[:system]

          require 'legion/cli/chat/context'
          @extra_dirs = options[:add_dir] || []
          prompt = Chat::Context.to_system_prompt(Dir.pwd, extra_dirs: @extra_dirs)

          @personality = options[:personality] || chat_setting(:personality)
          case @personality
          when 'concise'     then prompt += "\n\nBe extremely concise. Short answers, minimal explanation. Code over prose."
          when 'verbose'     then prompt += "\n\nBe thorough and detailed. Explain your reasoning step by step."
          when 'educational' then prompt += "\n\nBe educational. Explain concepts, provide context, teach as you help."
          end

          require 'legion/cli/chat/output_styles'
          style_injection = Chat::OutputStyles.system_prompt_injection
          prompt += "\n\n#{style_injection}" if style_injection

          prompt
        end

        def repl_loop(out:, **)
          require 'reline'

          loop do
            display_pending_notifications
            input = read_user_input
            break if input.nil? # Ctrl+D

            show_away_summary(out) if away?
            @last_active_at = Time.now

            stripped = input.strip

            if ['/edit', '/e'].include?(stripped)
              stripped = open_editor_prompt(out)
              next unless stripped
            end

            next if stripped.empty?

            if stripped.start_with?('!')
              handle_bang_command(command: stripped[1..], out: out)
              next
            end

            if stripped.start_with?('/')
              handled = handle_slash_command(input: stripped, out: out)
              next if handled
            end

            if stripped.start_with?('@')
              handled = handle_at_mention(stripped, out)
              next if handled
            end

            log.debug "user_message length=#{stripped.length}"
            print out.colorize('legion', :title)
            print out.dim(' > ')

            buffer = String.new
            tool_index = 0
            tool_total = 0
            turn_tool_calls = []
            @session.send_message(
              message:        stripped,
              human_turn:     $stdin.tty?,
              on_tool_call:   lambda { |tc|
                tool_index += 1
                log.debug "tool_call index=#{tool_index} inputs=#{tc.arguments.size}"
                turn_tool_calls << { name: tc.name, args: tc.arguments, result: nil }
                @session.emit(:tool_start, {
                                name: tc.name, args: tc.arguments,
                  index: tool_index, total: tool_total
                              })
                puts out.dim("  [tool] #{tc.name}(#{tc.arguments.keys.join(', ')})")
              },
              on_tool_result: lambda { |tr|
                result_preview = tr.to_s.lines.first(3).join.rstrip
                log.debug "tool_result index=#{tool_index} length=#{result_preview.length}"
                turn_tool_calls.last[:result] = result_preview if turn_tool_calls.last
                @session.emit(:tool_complete, {
                                name: 'tool', result_preview: result_preview,
                  index: tool_index, total: tool_total
                              })
                puts out.dim("  [result] #{result_preview}")
                worktree_auto_checkpoint
              }
            ) do |chunk|
              buffer << chunk.content if chunk.content
            end
            log.debug "response length=#{buffer.length} tokens_in=#{@session.stats[:input_tokens]} tokens_out=#{@session.stats[:output_tokens]}"
            print render_response(buffer, out)
            puts
            puts
          rescue Legion::CLI::Chat::Session::BudgetExceeded => e
            Legion::Exception::PrivateError.isolate(error: e, message: 'Budget exceeded') do |failure|
              handle_exception(failure, level: :warn, operation: :chat_budget, error_class: failure.error_class)
            end
            puts
            out.error(e.message)
            break
          rescue Interrupt => e
            Legion::Exception::PrivateError.isolate(error: e, message: 'Chat turn interrupted') do |failure|
              handle_exception(failure, level: :warn, operation: :interrupt_chat_turn, error_class: failure.error_class)
            end
            puts
            next
          rescue FrozenError
            raise
          rescue Legion::CLI::Error, RuntimeError, SystemCallError, IOError => e
            Legion::Exception::PrivateError.isolate(error: e, message: 'Chat turn failed') do |failure|
              handle_exception(failure, level: :error, operation: :chat_turn, error_class: failure.error_class)
            end
            puts
            out.error(e.is_a?(Legion::CLI::Error) ? e.message : 'Chat turn failed')
            puts
          end

          puts
          puts out.dim('Goodbye.')
          show_session_stats(out)
        end

        def read_user_input
          lines = []
          first_line = true

          loop do
            prompt = first_line ? prompt_string : continuation_prompt_string
            line = Reline.readline(prompt, first_line)
            return nil if line.nil? # Ctrl+D

            if line.rstrip.end_with?('\\')
              lines << line.rstrip.chomp('\\').rstrip
              first_line = false
              next
            end

            lines << line
            break
          end

          result = lines.join("\n")
          result.strip.empty? ? '' : result
        rescue Interrupt
          Legion::Logging.debug('ChatCommand#read_user_input interrupted during multiline input')
          raise if first_line

          puts
          nil
        end

        def prompt_string
          label = @plan_mode ? 'plan' : 'you'
          "\001\e[38;2;127;119;221m\002#{label}\001\e[0m\002 > "
        end

        def continuation_prompt_string
          "\001\e[2m\002 ... \001\e[0m\002 "
        end

        def open_editor_prompt(out)
          require 'tempfile'
          editor = ENV['VISUAL'] || ENV['EDITOR'] || 'vi'
          tmpfile = Tempfile.new(['legion-prompt', '.md'])
          tmpfile.write("# Write your prompt below, then save and close the editor\n\n")
          tmpfile.flush

          system("#{editor} #{tmpfile.path}")
          content = File.read(tmpfile.path, encoding: 'utf-8')
          lines = content.lines.reject { |l| l.start_with?('#') }.join.strip

          if lines.empty?
            out.warn('Empty prompt — editor cancelled.')
            return nil
          end

          chat_log.debug "editor_prompt length=#{lines.length}"
          lines
        rescue StandardError => e
          out.error("Editor failed: #{e.message}")
          nil
        ensure
          tmpfile&.close
          tmpfile&.unlink
        end

        def handle_slash_command(input:, out:, **)
          cmd, *args = input.split(' ', 2)
          log.debug 'slash_command'
          case cmd.downcase
          when '/quit', '/exit', '/q'
            show_session_stats(out)
            auto_save_session(out: out)
            cleanup_worktree(out) if @worktree_path
            raise SystemExit, 0
          when '/help', '/h'
            show_help(out)
          when '/cost'
            show_session_stats(out)
          when '/clear'
            @session.chat.reset_messages!
            log.info 'conversation cleared'
            out.success('Conversation cleared')
          when '/save'
            handle_save(name: args.first, out: out)
          when '/load'
            handle_load(name: args.first, out: out)
          when '/sessions'
            handle_sessions(out)
          when '/compact'
            handle_compact(args.first, out)
          when '/context'
            handle_context_stats(out)
          when '/fetch'
            handle_fetch(url: args.first, out: out)
          when '/rewind'
            handle_rewind(args.first, out)
          when '/memory'
            handle_memory(args.first, out)
          when '/search'
            handle_search(query: args.first, out: out)
          when '/agent'
            handle_agent(args.first, out)
          when '/agents'
            handle_agents_status(out)
          when '/plan'
            handle_plan_toggle(out)
          when '/swarm'
            handle_swarm(arg: args.first, out: out)
          when '/copy'
            handle_copy(out)
          when '/diff'
            handle_diff(out)
          when '/permissions'
            handle_permissions(args.first, out)
          when '/review'
            handle_review_in_session(scope: args.first, out: out)
          when '/status'
            handle_status(out)
          when '/new'
            handle_new_conversation(out: out)
          when '/personality'
            handle_personality(args.first, out)
          when '/style'
            handle_style(args, out)
          when '/model'
            if args.first
              @session.chat.with_model(model_id: args.first)
              log.info 'model_switch'
              out.success("Switched to model: #{args.first}")
            else
              puts "  Current model: #{@session.model_id}"
            end
          when '/commit'
            handle_commit_in_chat(out: out)
          when '/workers'
            handle_workers_in_chat(out)
          when '/dream'
            handle_dream_in_chat(out)
          else
            require 'legion/chat/skills'
            skill = Legion::Chat::Skills.find(cmd.delete_prefix('/'))
            if skill
              handle_skill(skill, args.first, out)
            else
              out.warn("Unknown command: #{cmd}. Type /help for available commands.")
            end
          end
          true
        end

        def handle_save(name:, out:, **)
          require 'legion/cli/chat/session_store'
          name ||= Time.now.strftime('%Y%m%d-%H%M%S')
          @session_name = name
          path = Legion::CLI::Chat::SessionStore.save(session: @session, name: name)
          out.success("Session saved: #{name} (#{path})")
        rescue Legion::CLI::Error, SystemCallError, IOError, EncodingError => e
          report = Legion::Exception::PrivateError.isolate(error: e, message: 'Save failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_save, error_class: failure.error_class)
          end
          out.error(report.message)
        end

        def handle_load(name:, out:, **)
          require 'legion/cli/chat/session_store'
          unless name
            out.error('Usage: /load <name>. Use /sessions to list saved sessions.')
            return
          end
          data = Legion::CLI::Chat::SessionStore.load(name: name)
          Legion::CLI::Chat::SessionStore.restore(session: @session, data: data)
          msg_count = data[:messages]&.length || 0
          out.success("Loaded session: #{name} (#{msg_count} messages)")
        rescue Legion::CLI::Error, SystemCallError, IOError, Legion::JSON::ParseError => e
          report = Legion::Exception::PrivateError.isolate(error: e, message: 'Could not restore the saved session') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_load, error_class: failure.error_class)
          end
          out.error(report.message)
        end

        def handle_sessions(_out)
          require 'legion/cli/chat/session_store'
          sessions = Chat::SessionStore.list
          if sessions.empty?
            puts '  No saved sessions.'
            return
          end
          puts '  Recent Sessions:'
          sessions.first(10).each_with_index do |s, idx|
            age = Time.now - s[:modified]
            ago = if age < 3600
                    "#{(age / 60).round}m ago"
                  elsif age < 86_400
                    "#{(age / 3600).round}h ago"
                  else
                    "#{(age / 86_400).round}d ago"
                  end
            cwd = s[:cwd] ? abbreviate_path(s[:cwd]) : '?'
            msgs = s[:message_count] || '?'
            puts format('    %<idx>d. [%<ago>s] %-24<name>s %<cwd>s  (%<msgs>s messages)',
                        idx: idx + 1, ago: ago, name: s[:name], cwd: cwd, msgs: msgs)
          end
        end

        def show_help(out)
          out.header('Chat Commands')
          out.detail({
                       '/help'                  => 'Show this help',
                       '/quit'                  => 'Exit chat',
                       '/cost'                  => 'Show per-model cost breakdown and session stats',
                       '/status'                => 'Detailed session status (model, tokens, context, permissions)',
                       '/compact [STRATEGY]'    => 'Compress history (auto, dedup, summarize)',
                       '/context'               => 'Show context window stats',
                       '/clear'                 => 'Clear conversation history',
                       '/new'                   => 'Start new conversation (same session)',
                       '/copy'                  => 'Copy last response to clipboard',
                       '/diff'                  => 'Show git diff of working directory',
                       '/save NAME'             => 'Save session to disk',
                       '/load NAME'             => 'Load a saved session',
                       '/fetch URL'             => 'Fetch a web page into context',
                       '/search QUERY'          => 'Web search and inject results into context',
                       '/rewind [N|FILE]'       => 'Undo file edits (last, N steps, or specific file)',
                       '/memory [add TEXT]'     => 'View or add persistent memory',
                       '/agent TASK'            => 'Spawn a background subagent',
                       '/agents'                => 'Show running subagents',
                       '/plan'                  => 'Toggle plan mode (read-only)',
                       '/review [SCOPE]'        => 'Code review (staged, uncommitted, or branch)',
                       '/permissions [MODE]'    => 'View or switch permission mode (interactive, auto_approve, read_only)',
                       '/personality [STYLE]'   => 'Set communication style (concise, verbose, educational)',
                       '/style [list|set|show]' => 'Manage output styles from .legionio/output-styles/',
                       '/swarm NAME|PROMPT'     => 'Run a swarm workflow or auto-generate one',
                       '/sessions'              => 'List saved sessions',
                       '/model X'               => 'Switch model',
                       '/edit'                  => 'Open $EDITOR for long prompts',
                       '/commit'                => 'Generate AI commit message and commit staged changes',
                       '/workers'               => 'List digital workers from running daemon',
                       '/dream'                 => 'Request a GAIA review for the current owner'
                     })
          puts
          puts out.dim('  End a line with \\ for multiline input. !command runs a shell command inline.')
          puts out.dim('  Sessions auto-saved on exit.')
        end

        def handle_compact(strategy_arg, out)
          require 'legion/cli/chat/context_manager'
          strategy = (strategy_arg || 'auto').to_sym
          before = Chat::ContextManager.stats(@session)

          result = Chat::ContextManager.compact(@session, strategy: strategy)
          unless result[:compacted]
            out.warn("Compact: #{result[:reason]}")
            return
          end

          after = Chat::ContextManager.stats(@session)
          chat_log.info "compact strategy=#{strategy} before=#{before[:message_count]} after=#{after[:message_count]}"

          steps = result[:steps]&.map { |s| "#{s[:action]}(#{s[:removed] || s[:method]})" }&.join(', ')
          detail = steps ? " [#{steps}]" : ''
          out.success("Compacted #{before[:message_count]} -> #{after[:message_count]} messages#{detail}")
        rescue StandardError => e
          out.error("Compact failed: #{e.message}")
        end

        def handle_context_stats(out)
          require 'legion/cli/chat/context_manager'
          stats = Chat::ContextManager.stats(@session)
          out.header('Context Window')
          out.detail({
                       'Messages'         => stats[:message_count].to_s,
                       'Estimated tokens' => format('%<tokens>s', tokens: stats[:estimated_tokens].to_s.gsub(/(\d)(?=(\d{3})+$)/, '\1,')),
                       'Characters'       => format('%<chars>s', chars: stats[:char_count].to_s.gsub(/(\d)(?=(\d{3})+$)/, '\1,')),
                       'By role'          => stats[:by_role].map { |r, c| "#{r}: #{c}" }.join(', '),
                       'Auto-compact at'  => "#{Chat::ContextManager::COMPACT_THRESHOLD} messages",
                       'Should compact?'  => Chat::ContextManager.should_auto_compact?(@session) ? 'yes' : 'no'
                     })
        end

        def handle_fetch(url:, out:, **)
          unless url && !url.strip.empty?
            out.error('Usage: /fetch <url>')
            return
          end

          require 'legion/cli/chat/web_fetch'
          out.header("Fetching #{url}...")
          content = Legion::CLI::Chat::WebFetch.fetch(url.strip)
          log.info "web_fetch length=#{content.length}"

          @session.chat.add_message(role: :user, content: "Content from #{url}:\n\n#{content}")
          out.success("Fetched #{content.length} chars into context. Ask questions about it.")
        rescue Legion::CLI::Chat::WebFetch::FetchError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Fetch failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_web_fetch, error_class: failure.error_class)
          end
          out.error('Fetch failed')
        end

        def handle_memory(arg, out)
          require 'legion/cli/chat/memory_store'
          if arg&.start_with?('add ')
            text = arg.sub('add ', '').strip
            if text.empty?
              out.error('Usage: /memory add <text>')
              return
            end
            path = Chat::MemoryStore.add(text)
            chat_log.info "memory_add length=#{text.length}"
            out.success("Saved to project memory (#{path})")
          else
            entries = Chat::MemoryStore.list
            global_entries = Chat::MemoryStore.list(scope: :global)
            if entries.empty? && global_entries.empty?
              out.warn('No memory entries. Use /memory add <text> to save something.')
              return
            end
            unless global_entries.empty?
              puts out.dim('  Global:')
              global_entries.each { |e| puts "    - #{e}" }
            end
            unless entries.empty?
              puts out.dim('  Project:')
              entries.each { |e| puts "    - #{e}" }
            end
          end
        end

        def handle_search(query:, out:, **)
          unless query && !query.strip.empty?
            out.error('Usage: /search <query>')
            return
          end

          require 'legion/cli/chat/web_search'
          out.header("Searching: #{query}...")
          results = Legion::CLI::Chat::WebSearch.search(query.strip)
          log.info "web_search results=#{results[:results].length}"

          summary = results[:results].map { |r| "- [#{r[:title]}](#{r[:url]})\n  #{r[:snippet]}" }.join("\n\n")
          context = "Web search results for '#{query}':\n\n#{summary}"

          context += "\n\n---\n\nTop result content:\n\n#{results[:fetched_content]}" if results[:fetched_content]

          @session.chat.add_message(role: :user, content: context)
          out.success("#{results[:results].length} results injected into context.")
        rescue Legion::CLI::Chat::WebSearch::SearchError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Search failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_web_search, error_class: failure.error_class)
          end
          out.error('Search failed')
        end

        def handle_swarm(arg:, out:, **)
          unless arg && !arg.strip.empty?
            out.error('Usage: /swarm <workflow-name> or /swarm <task description>')
            return
          end

          workflow_path = File.join(Dir.pwd, '.legion/swarms', "#{arg.strip}.json")
          if File.exist?(workflow_path)
            log.info 'swarm_start'
            out.header("Starting swarm: #{arg.strip}")
            Thread.new do
              Legion::CLI::Swarm.new.invoke(:start, [arg.strip])
            rescue FrozenError
              raise
            rescue Legion::CLI::Error, SystemCallError, IOError, RuntimeError => e
              Legion::Exception::PrivateError.isolate(error: e, message: 'Swarm failed') do |failure|
                handle_exception(failure, level: :warn, operation: :chat_swarm, error_class: failure.error_class)
              end
              puts out.dim("\n  [swarm] Request failed")
            end
            out.success('Swarm running in background. Results will appear when done.')
          else
            log.info "swarm_generate prompt_length=#{arg.length}"
            out.warn("No workflow file found for '#{arg.strip}'. Auto-generation from prompt is planned but not yet implemented.")
            out.dim("  Create a workflow file at: #{workflow_path}")
          end
        end

        def handle_plan_toggle(out)
          @plan_mode = !@plan_mode
          if @plan_mode
            # Keep only read-tier tools (both builtin and extension)
            read_only_tools = @session.chat.instance_variable_get(:@tools)&.select do |t|
              t.is_a?(Class) && Chat::Permissions.tier_for(t) == :read
            end
            @saved_tools = @session.chat.instance_variable_get(:@tools)
            @session.chat.instance_variable_set(:@tools, read_only_tools || [])
            chat_log.info 'plan_mode enabled'
            out.success('Plan mode ON — read-only (no writes, edits, or commands)')
          else
            @session.chat.instance_variable_set(:@tools, @saved_tools) if @saved_tools
            @saved_tools = nil
            chat_log.info 'plan_mode disabled'
            out.success('Plan mode OFF — all tools available')
          end
        end

        def handle_agent(task, out)
          unless task && !task.strip.empty?
            out.error('Usage: /agent <task description>')
            return
          end

          require 'legion/cli/chat/subagent'
          result = Chat::Subagent.spawn(
            task:        task.strip,
            model:       @session.model_id,
            on_complete: lambda { |id, res|
              output = res[:output] || res[:error] || 'No output'
              @session.chat.add_message(
                role:    :user,
                content: "Subagent #{id} result:\n\n#{output}"
              )
              puts out.dim("\n  [subagent #{id}] Complete. Results added to context.")
              print prompt_string
            }
          )

          if result[:error]
            out.error(result[:error])
          else
            chat_log.info "subagent_spawn id=#{result[:id]} task_length=#{task.length}"
            out.success("Subagent #{result[:id]} started. Results will appear when done.")
          end
        end

        def handle_agents_status(out)
          require 'legion/cli/chat/subagent'
          agents = Chat::Subagent.running
          if agents.empty?
            out.warn('No subagents running.')
            return
          end

          out.header("Running Subagents (#{agents.length})")
          agents.each do |a|
            elapsed = a[:elapsed].round(1)
            puts "  #{a[:id]}  #{elapsed}s  #{a[:task][0..60]}"
          end
        end

        def handle_at_mention(input, out)
          require 'legion/cli/chat/agent_delegator'
          parsed = Chat::AgentDelegator.parse(input)
          return false unless parsed

          Chat::AgentDelegator.dispatch(
            agent_name: parsed[:agent_name],
            task:       parsed[:task],
            session:    @session,
            out:        out,
            chat_log:   chat_log
          )
          true
        end

        def load_custom_agents
          require 'legion/cli/chat/agent_registry'
          agents = Chat::AgentRegistry.load_agents
          return if agents.empty?

          names = agents.keys.join(', ')
          @session.chat.add_message(
            role:    :user,
            content: "Available custom agents: #{names}. Use @name to delegate tasks to them."
          )
        end

        def load_memory_context
          require 'legion/cli/chat/memory_store'
          parts = []

          context = Chat::MemoryStore.load_context
          parts << context if context

          require 'legion/cli/chat/team_memory'
          team_context = Chat::TeamMemory.load_context
          parts << team_context if team_context

          return if parts.empty?

          @session.chat.add_message(
            role:    :user,
            content: "The following is persistent memory from previous sessions:\n\n#{parts.join("\n\n---\n\n")}\n\nUse this context as needed."
          )
        end

        def handle_rewind(arg, out)
          if @worktree_path
            handle_worktree_rewind(arg, out)
            return
          end

          require 'legion/cli/chat/checkpoint'
          if Chat::Checkpoint.entries.none?
            out.warn('No checkpoints available to rewind.')
            return
          end

          if arg.nil? || arg.strip.empty?
            restored = Chat::Checkpoint.rewind(1)
          elsif arg.strip.match?(/\A\d+\z/)
            restored = Chat::Checkpoint.rewind(arg.strip.to_i)
          else
            entry = Chat::Checkpoint.rewind_file(arg.strip)
            restored = entry ? [entry] : []
          end

          if restored.empty?
            out.warn('Nothing to rewind.')
          else
            restored.each do |e|
              label = e.existed ? 'restored' : 'deleted (was new)'
              puts out.dim("  #{File.basename(e.path)}: #{label}")
            end
            chat_log.info "rewind count=#{restored.length}"
            out.success("Rewound #{restored.length} edit(s)")
          end
        end

        def handle_bang_command(command:, out:, **)
          command = command.strip
          if command.empty?
            out.error('Usage: !<command> (e.g., !ls, !git status)')
            return
          end

          log.debug 'bang_command'
          puts out.dim("  $ #{command}")
          output = `#{command} 2>&1`
          status = $CHILD_STATUS&.exitstatus || 0
          puts output unless output.empty?
          puts out.dim("  [exit #{status}]")

          @session.chat.add_message(
            role:    :user,
            content: "Shell command: #{command}\nExit code: #{status}\n\n#{output}"
          )
        rescue SystemCallError, IOError => e
          report = Legion::Exception::PrivateError.isolate(error: e, message: 'Command failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_command, error_class: failure.error_class)
          end
          out.error(report.message)
        end

        def handle_copy(out)
          messages = @session.chat.messages
          last_assistant = messages.reverse.find do |m|
            m[:role] == :assistant || m.role == :assistant
          rescue StandardError => e
            Legion::Logging.debug("ChatCommand#handle_copy message role check failed: #{e.message}")
            false
          end
          unless last_assistant
            out.warn('No assistant response to copy.')
            return
          end

          content = last_assistant.respond_to?(:content) ? last_assistant.content : last_assistant[:content]
          IO.popen('pbcopy', 'w') { |io| io.write(content) }
          chat_log.info "copy length=#{content.length}"
          out.success("Copied #{content.length} chars to clipboard")
        rescue Errno::ENOENT => e
          Legion::Logging.debug("ChatCommand#handle_copy pbcopy not available: #{e.message}")
          out.error('pbcopy not available (macOS only). Use terminal selection instead.')
        rescue StandardError => e
          out.error("Copy failed: #{e.message}")
        end

        def handle_diff(out)
          diff = `git diff 2>/dev/null`
          untracked = `git ls-files --others --exclude-standard 2>/dev/null`.strip

          if diff.empty? && untracked.empty?
            out.warn('No changes detected.')
            return
          end

          puts render_response("```diff\n#{diff}```", out) unless diff.empty?

          return if untracked.empty?

          puts out.dim("\n  Untracked files:")
          untracked.each_line { |f| puts out.dim("    #{f.strip}") }
        end

        def handle_permissions(mode, out)
          require 'legion/cli/chat/permissions'
          unless mode
            current = Chat::Permissions.mode
            puts "  Current mode: #{current}"
            puts out.dim('  Available: interactive, auto_approve, read_only')
            return
          end

          sym = mode.strip.to_sym
          valid = %i[interactive auto_approve read_only]
          unless valid.include?(sym)
            out.error("Invalid mode: #{mode}. Choose: #{valid.join(', ')}")
            return
          end

          Chat::Permissions.mode = sym
          chat_log.info "permissions_switch to=#{sym}"
          out.success("Permission mode: #{sym}")
        end

        def handle_review_in_session(scope:, out:, **)
          scope = (scope || '').strip
          diff = case scope
                 when 'staged' then `git diff --staged 2>/dev/null`
                 when 'branch' then `git diff main...HEAD 2>/dev/null`
                 when '', 'uncommitted' then `git diff 2>/dev/null`
                 else
                   out.error('Usage: /review [staged|uncommitted|branch]')
                   return
                 end

          if diff.empty?
            out.warn("No #{scope.empty? ? 'uncommitted' : scope} changes to review.")
            return
          end

          diff = diff[0..12_000] if diff.length > 12_000

          log.info "review_in_session scope=#{scope.empty? ? 'uncommitted' : scope} diff_length=#{diff.length}"
          out.header('Reviewing changes...')

          prompt = <<~PROMPT
            Review the following code diff. For each finding, prefix with severity:
            CRITICAL: bugs, security vulnerabilities, data loss risks
            WARNING: logic errors, performance issues, bad practices
            SUGGESTION: style improvements, refactoring opportunities
            NOTE: observations, questions

            End with a one-line SUMMARY.

            ```diff
            #{diff}
            ```
          PROMPT

          print out.colorize('legion', :title)
          print out.dim(' > ')
          buffer = String.new
          @session.send_message(message: prompt) { |chunk| buffer << chunk.content if chunk.content }
          print render_response(buffer, out)
          puts
          puts
        rescue FrozenError
          raise
        rescue Legion::CLI::Error, Legion::CLI::Chat::Session::BudgetExceeded, SystemCallError, IOError, RuntimeError => e
          report = Legion::Exception::PrivateError.isolate(error: e, message: 'Review failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_review, error_class: failure.error_class)
          end
          out.error(report.message)
        end

        def handle_status(out)
          require 'legion/cli/chat/permissions'
          s = @session.stats
          elapsed = @session.elapsed.round(1)
          msgs = @session.chat.messages

          details = {
            'Model'       => @session.model_id,
            'Duration'    => "#{elapsed}s",
            'Messages'    => "#{s[:messages_sent]} sent, #{s[:messages_received]} received (#{msgs.length} in context)",
            'Permissions' => Chat::Permissions.mode.to_s,
            'Plan mode'   => @plan_mode ? 'ON' : 'OFF'
          }
          details['Input tokens']  = s[:input_tokens].to_s if s[:input_tokens]
          details['Output tokens'] = s[:output_tokens].to_s if s[:output_tokens]
          cost = @session.estimated_cost
          details['Est. cost'] = format('$%.4f', cost) if cost.positive?
          details['Personality'] = @personality || 'default'
          details['Directories'] = ([@work_dir || Dir.pwd] + (@extra_dirs || [])).join(', ')

          out.header('Session Status')
          out.detail(details)
        end

        def handle_new_conversation(out:, **)
          auto_save_session(out: out)
          @session.chat.reset_messages!
          @auto_saved = false
          @session_name = nil
          @session.stats[:messages_sent] = 0
          @session.stats[:messages_received] = 0
          @session.stats[:started_at] = Time.now
          @session.stats[:input_tokens] = 0
          @session.stats[:output_tokens] = 0

          system_prompt = build_system_prompt
          @session.chat.with_instructions(system_prompt)
          load_memory_context

          log.info 'new_conversation'
          out.success('New conversation started (previous session saved)')
        end

        def handle_personality(style, out)
          unless style
            puts "  Current: #{@personality || 'default'}"
            puts out.dim('  Available: concise, verbose, educational, default')
            return
          end

          valid = %w[concise verbose educational default]
          style = style.strip.downcase
          unless valid.include?(style)
            out.error("Invalid style: #{style}. Choose: #{valid.join(', ')}")
            return
          end

          @personality = style == 'default' ? nil : style
          instructions = {
            'concise'     => 'Be extremely concise. Short answers, minimal explanation. Code over prose.',
            'verbose'     => 'Be thorough and detailed. Explain your reasoning step by step.',
            'educational' => 'Be educational. Explain concepts, provide context, teach as you help.'
          }
          instruction = instructions[@personality]

          @session.chat.add_message(role: :user, content: "Style instruction: #{instruction}") if instruction

          chat_log.info "personality_switch to=#{style}"
          out.success("Personality: #{style}")
        end

        def handle_style(args, out)
          require 'legion/cli/chat/output_styles'
          subcmd = args.first

          case subcmd
          when 'list', nil
            styles = Chat::OutputStyles.discover
            if styles.empty?
              puts '  No output styles found. Create .md files in .legionio/output-styles/ or ~/.legionio/output-styles/'
              return
            end
            styles.each do |s|
              active = s[:active] ? '*' : ' '
              puts "  #{active} #{s[:name]} — #{s[:description]}"
            end
          when 'show'
            name = args[1]
            unless name
              out.error('Usage: /style show <name>')
              return
            end
            style = Chat::OutputStyles.find(name)
            if style
              puts "  Name: #{style[:name]}"
              puts "  Description: #{style[:description]}"
              puts "  Active: #{style[:active]}"
              puts "  Path: #{style[:path]}"
              puts "\n#{style[:content]}"
            else
              out.error("Style '#{name}' not found")
            end
          when 'set'
            name = args[1]
            unless name
              out.error('Usage: /style set <name>')
              return
            end
            if Chat::OutputStyles.activate(name)
              instruction = Chat::OutputStyles.find(name)&.dig(:content)
              @session.chat.add_message(role: :user, content: "Style instruction: #{instruction}") if instruction
              out.success("Output style set to: #{name}")
            else
              out.error("Style '#{name}' not found")
            end
          else
            out.error("Unknown /style subcommand: #{subcmd}. Use: list, show, set")
          end
        end

        def show_session_stats(out)
          s = @session.stats
          elapsed = @session.elapsed.round(1)
          breakdown = @session.cost_breakdown

          if breakdown.any?
            out.header('Session Cost Summary')
            rows = breakdown.map do |entry|
              [entry[:model],
               format_number(entry[:input_tokens]),
               format_number(entry[:output_tokens]),
               format('$%.4f', entry[:cost])]
            end
            total_cost = @session.estimated_cost
            rows << ['Total',
                     format_number(s[:input_tokens] || 0),
                     format_number(s[:output_tokens] || 0),
                     format('$%.4f', total_cost)]
            out.table(['Model', 'Input Tokens', 'Output Tokens', 'Cost'], rows)
          end

          cache = @session.cache_hits_tokens
          puts "  Cache hits: #{format_number(cache)} tokens saved" if cache.positive?

          duration_min = (elapsed / 60.0).round(1)
          label = duration_min >= 1.0 ? "#{duration_min} minutes" : "#{elapsed}s"
          puts "  Session duration: #{label}"
          puts "  Messages: #{s[:messages_sent]} sent, #{s[:messages_received]} received"
        end

        def format_number(num)
          num.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
        end

        def restore_session(out:, **)
          require 'legion/cli/chat/session_store'
          if options[:continue] || options[:resume_latest]
            name = Legion::CLI::Chat::SessionStore.latest
            @session_name = name
          elsif options[:resume]
            name = options[:resume]
            @session_name = name
          elsif options[:fork]
            name = options[:fork]
            @session_name = nil # fork: save as new on exit
          end

          data = Legion::CLI::Chat::SessionStore.load(name: name)
          Legion::CLI::Chat::SessionStore.restore(session: @session, data: data)
          msg_count = data[:messages]&.length || 0
          cwd_info = data[:cwd] ? " from #{abbreviate_path(data[:cwd])}" : ''
          label = options[:fork] ? 'Forked from' : 'Resumed'
          out.success("#{label} session: #{name}#{cwd_info} (#{msg_count} messages)")

          if data[:recovery_state] && data[:recovery_state] != :none
            out.warn("Session was interrupted (#{data[:recovery_state]}). Auto-recovering.")
            @recovery_message = data[:recovery_message]
          end

          log.info "session_restore messages=#{msg_count} recovery=#{data[:recovery_state]} mode=#{options[:fork] ? 'fork' : 'resume'}"
        end

        def send_recovery_message(out:, **)
          return unless @recovery_message

          log.info 'sending recovery message'
          buffer = String.new
          @session.send_message(message: @recovery_message) { |chunk| buffer << chunk.content if chunk.content }
          print render_response(buffer, out)
          puts
          puts
          @recovery_message = nil
        rescue FrozenError
          raise
        rescue Legion::CLI::Error, Legion::CLI::Chat::Session::BudgetExceeded, RuntimeError, SystemCallError, IOError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Chat recovery failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_recovery, error_class: failure.error_class)
          end
        end

        def abbreviate_path(path)
          home = Dir.home
          path.start_with?(home) ? path.sub(home, '~') : path
        end

        def auto_save_session(out:, **)
          return if @auto_saved
          return if incognito?
          return unless @session
          return if @session.stats[:messages_sent].zero?

          @auto_saved = true
          require 'legion/cli/chat/session_store'
          name = @session_name || "auto-#{Time.now.strftime('%Y%m%d-%H%M%S')}"
          Legion::CLI::Chat::SessionStore.save(session: @session, name: name)
          log.info 'auto_save'
          out&.dim("  Session saved: #{name}")&.then { |msg| puts msg }
        rescue FrozenError
          raise
        rescue Legion::CLI::Error, RuntimeError, SystemCallError, IOError, EncodingError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'Session autosave failed') do |failure|
            handle_exception(failure, level: :error, operation: :chat_auto_save, error_class: failure.error_class)
          end
        end

        def handle_commit_in_chat(out:, **)
          require 'open3'
          stdout, _stderr, _status = Open3.capture3('git', 'diff', '--cached', '--stat')
          if stdout.strip.empty?
            out.warn('No staged changes. Stage files with `git add` first.')
            return
          end
          out.header('Staged Changes')
          puts stdout
          out.info('Generating commit message...')
          diff_output, = Open3.capture3('git', 'diff', '--cached')
          prompt = 'Generate a concise git commit message (lowercase, imperative mood, 1-2 sentences) ' \
                   "for these staged changes:\n\n```diff\n#{diff_output[0..4000]}\n```\n\n" \
                   'Respond with ONLY the commit message, nothing else.'
          response = @session.send_message(message: prompt)
          msg = response.content.strip.gsub(/\A["'`]+|["'`]+\z/, '')
          out.spacer
          puts "  #{msg}"
          out.spacer
          print '  Commit with this message? [y/N] '
          if $stdin.gets&.strip&.downcase == 'y'
            system('git', 'commit', '-m', msg)
            out.success('Committed!')
          else
            out.info('Cancelled.')
          end
        rescue FrozenError
          raise
        rescue Legion::CLI::Error, Legion::CLI::Chat::Session::BudgetExceeded, SystemCallError, IOError, RuntimeError => e
          report = Legion::Exception::PrivateError.isolate(error: e, message: 'Commit failed') do |failure|
            handle_exception(failure, level: :warn, operation: :chat_commit, error_class: failure.error_class)
          end
          out.error(report.message)
        end

        def handle_workers_in_chat(out)
          require 'net/http'
          require 'json'
          port = api_port_for_chat
          uri = URI("http://localhost:#{port}/api/workers")
          response = Net::HTTP.get_response(uri)
          parsed = ::JSON.parse(response.body, symbolize_names: true)
          workers = parsed[:data] || []
          if workers.empty?
            out.info('No digital workers registered.')
            return
          end
          out.header("Digital Workers (#{workers.size})")
          rows = workers.map do |w|
            [w[:worker_id].to_s[0..7], w[:name], w[:lifecycle_state], w[:consent_tier], w[:team] || '-']
          end
          out.table(%w[ID Name State Consent Team], rows)
        rescue Errno::ECONNREFUSED => e
          Legion::Logging.debug("ChatCommand#handle_workers_in_chat daemon not running: #{e.message}")
          out.warn('Daemon not running. Use `legion worker list` from another terminal.')
        rescue StandardError => e
          Legion::Logging.warn("ChatCommand#handle_workers_in_chat failed: #{e.message}")
          out.error("Failed to fetch workers: #{e.message}")
        end

        def handle_dream_in_chat(out)
          client = dream_client
          return out.error('Dream reviews require an active local chat. Use legionio dream for another host.') unless client

          client.request_dream(out: out)
        end

        def dream_client(**)
          require 'uri'
          require 'legion/llm/call/daemon_client'
          require 'legion/identity/middleware'
          require 'legion/cli/gaia_command'
          return @dream_client if @dream_client

          uri = ::URI.parse(Legion::LLM::Call::DaemonClient.daemon_url.to_s)
          return unless uri.is_a?(::URI::HTTP) && Legion::Identity::Middleware::LOOPBACK_BINDS.include?(uri.hostname)
          return if uri.userinfo || uri.query || uri.fragment || !['', '/'].include?(uri.path)

          @dream_client = Legion::CLI::Gaia.new([], { host: uri.hostname, port: uri.port, tls: uri.scheme == 'https',
                                                   identity_token_file: options[:identity_token_file] }.compact)
        rescue ::URI::InvalidURIError
          raise Legion::CLI::Error, 'The configured daemon address is invalid', cause: nil
        end

        def handle_skill(skill, args_text, out)
          out.info("Running skill: #{skill[:name]}")
          user_input = args_text || ''
          system_prompt = skill[:prompt]

          @session.chat.ask(user_input) do |msg|
            msg.system_prompt = system_prompt if system_prompt && msg.respond_to?(:system_prompt=)
          end
        rescue StandardError => e
          out.error("Skill error: #{e.message}")
        end

        def api_port_for_chat
          4567
        end

        def setup_worktree(out)
          require 'legion/extensions/exec/helpers/worktree'
          @worktree_task_id = "chat-#{SecureRandom.hex(4)}"
          @checkpoint_count = 0
          wt = Legion::Extensions::Exec::Helpers::Worktree.create(task_id: @worktree_task_id)
          if wt[:success]
            @worktree_path = wt[:path]
            Dir.chdir(@worktree_path)
            out.success("Worktree created: #{@worktree_path} (branch: #{wt[:branch]})")
            chat_log.info "worktree created path=#{@worktree_path} branch=#{wt[:branch]}"
          else
            out.warn("Worktree creation failed: #{wt[:reason]}. Continuing without worktree.")
            chat_log.warn "worktree creation failed: #{wt.inspect}"
          end
        rescue LoadError => e
          Legion::Logging.debug("ChatCommand#setup_worktree lex-exec not available: #{e.message}")
          out.warn('lex-exec not available. --worktree requires lex-exec. Continuing without worktree.')
        end

        def worktree_auto_checkpoint
          return unless @worktree_path

          require 'legion/extensions/exec/helpers/checkpoint'
          @checkpoint_count += 1
          Legion::Extensions::Exec::Helpers::Checkpoint.save(
            worktree_path: @worktree_path,
            label:         "step-#{@checkpoint_count}",
            task_id:       @worktree_task_id
          )
        rescue StandardError => e
          chat_log.debug "worktree checkpoint failed: #{e.message}"
        end

        def handle_worktree_rewind(arg, out)
          require 'legion/extensions/exec/helpers/checkpoint'
          list = Legion::Extensions::Exec::Helpers::Checkpoint.list_checkpoints(task_id: @worktree_task_id)
          if list[:checkpoints].empty?
            out.warn('No worktree checkpoints available.')
            return
          end

          label = if arg.nil? || arg.strip.empty?
                    list[:checkpoints].last[:label]
                  elsif arg.strip.match?(/\A\d+\z/)
                    target = [list[:checkpoints].size - arg.strip.to_i, 0].max
                    list[:checkpoints][target][:label]
                  else
                    arg.strip
                  end

          result = Legion::Extensions::Exec::Helpers::Checkpoint.restore(
            worktree_path: @worktree_path, label: label, task_id: @worktree_task_id
          )
          if result[:success]
            chat_log.info "worktree rewind to #{label}"
            out.success("Restored to checkpoint: #{label}")
          else
            out.warn("Rewind failed: #{result[:message]}")
          end
        end

        def cleanup_worktree(out)
          require 'legion/extensions/exec/helpers/worktree'
          require 'legion/extensions/exec/helpers/checkpoint'

          checkpoints = Legion::Extensions::Exec::Helpers::Checkpoint.list_checkpoints(task_id: @worktree_task_id)
          if checkpoints[:checkpoints].any?
            out.info("Worktree has #{checkpoints[:checkpoints].size} checkpoint(s). Branch: legion/#{@worktree_task_id}")
            out.info('Worktree preserved. Merge manually or run: git worktree remove <path>')
          else
            Legion::Extensions::Exec::Helpers::Worktree.remove(task_id: @worktree_task_id)
            out.info('Worktree removed (no checkpoints).')
          end
        rescue StandardError => e
          chat_log.warn "worktree cleanup error: #{e.message}"
        end
      end
    end
  end
end
