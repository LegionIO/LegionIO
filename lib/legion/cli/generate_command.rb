# frozen_string_literal: true

require 'legion/cli/command'

require 'fileutils'

module Legion
  module CLI
    class Generate < Legion::CLI::Command
      ACTOR_PARENTS = {
        'subscription' => 'Legion::Extensions::Actors::Subscription',
        'every'        => 'Legion::Extensions::Actors::Every',
        'poll'         => 'Legion::Extensions::Actors::Poll',
        'once'         => 'Legion::Extensions::Actors::Once',
        'loop'         => 'Legion::Extensions::Actors::Loop'
      }.freeze

      def self.exit_on_failure?
        true
      end

      desc 'runner NAME', 'Add a runner to the current LEX'
      option :functions, type: :string, desc: 'Comma-separated function names to scaffold'
      def runner(name)
        out = formatter
        lex = detect_lex(out)

        runner_path = "lib/legion/extensions/#{lex}/runners/#{name}.rb"
        spec_path = "spec/runners/#{name}_spec.rb"

        ensure_dir(File.dirname(runner_path))
        ensure_dir(File.dirname(spec_path))

        class_name = name.split('_').map(&:capitalize).join
        lex_class = lex.split('_').map(&:capitalize).join

        functions = (options[:functions] || 'execute').split(',').map(&:strip)

        File.write(runner_path, runner_template(lex, lex_class, name, class_name, functions))
        File.write(spec_path, runner_spec_template(lex, lex_class, name, class_name, functions))

        out.success("Created #{runner_path}")
        out.success("Created #{spec_path}")

        return unless functions.any?

        out.spacer
        cli_output.puts "  Functions scaffolded: #{functions.join(', ')}"
        cli_output.puts "  Add actors with: legion generate actor #{name} --type subscription"
      end

      desc 'actor NAME', 'Add an actor to the current LEX'
      option :type, type: :string, default: 'subscription',
                    enum: %w[subscription every poll once loop],
                    desc: 'Actor execution type'
      option :runner, type: :string, desc: 'Associated runner name'
      option :interval, type: :numeric, default: 60, desc: 'Interval in seconds (for every/poll types)'
      def actor(name)
        out = formatter
        lex = detect_lex(out)

        actor_path = "lib/legion/extensions/#{lex}/actors/#{name}.rb"
        spec_path = "spec/actors/#{name}_spec.rb"

        ensure_dir(File.dirname(actor_path))
        ensure_dir(File.dirname(spec_path))

        class_name = name.split('_').map(&:capitalize).join
        lex_class = lex.split('_').map(&:capitalize).join
        actor_type = options[:type]
        runner_name = options[:runner] || name
        interval = options[:interval]

        actor_opts = { lex_class: lex_class, class_name: class_name, type: actor_type,
                       runner_name: runner_name, interval: interval }
        File.write(actor_path, actor_template(**actor_opts))
        File.write(spec_path, actor_spec_template(**actor_opts))

        out.success("Created #{actor_path}")
        out.success("Created #{spec_path}")
        cli_output.puts "  Actor type: #{actor_type}"
      end

      desc 'exchange NAME', 'Add a transport exchange to the current LEX'
      def exchange(name)
        out = formatter
        lex = detect_lex(out)

        exchange_path = "lib/legion/extensions/#{lex}/transport/exchanges/#{name}.rb"
        ensure_dir(File.dirname(exchange_path))

        class_name = name.split('_').map(&:capitalize).join
        lex_class = lex.split('_').map(&:capitalize).join

        File.write(exchange_path, exchange_template(lex, lex_class, name, class_name))
        out.success("Created #{exchange_path}")
      end

      desc 'queue NAME', 'Add a transport queue to the current LEX'
      option :exchange, type: :string, desc: 'Exchange to bind to'
      def queue(name)
        out = formatter
        lex = detect_lex(out)

        queue_path = "lib/legion/extensions/#{lex}/transport/queues/#{name}.rb"
        ensure_dir(File.dirname(queue_path))

        class_name = name.split('_').map(&:capitalize).join
        lex_class = lex.split('_').map(&:capitalize).join

        File.write(queue_path, queue_template(lex, lex_class, name, class_name))
        out.success("Created #{queue_path}")
      end

      desc 'message NAME', 'Add a transport message to the current LEX'
      def message(name)
        out = formatter
        lex = detect_lex(out)

        message_path = "lib/legion/extensions/#{lex}/transport/messages/#{name}.rb"
        ensure_dir(File.dirname(message_path))

        class_name = name.split('_').map(&:capitalize).join
        lex_class = lex.split('_').map(&:capitalize).join

        File.write(message_path, message_template(lex, lex_class, name, class_name))
        out.success("Created #{message_path}")
      end

      desc 'absorber NAME', 'Add an absorber to the current LEX'
      option :url_pattern, type: :string, default: 'example.com/path/*', desc: 'URL pattern to match'
      def absorber(name)
        out = formatter
        lex = detect_lex(out)

        snake = name.downcase.gsub(/[^a-z0-9]/, '_')
        class_name = snake.split('_').map(&:capitalize).join
        lex_class = lex.split('_').map(&:capitalize).join
        url_pat = options[:url_pattern]

        absorber_path = "lib/legion/extensions/#{lex}/absorbers/#{snake}.rb"
        spec_path = "spec/absorbers/#{snake}_spec.rb"

        ensure_dir(File.dirname(absorber_path))
        ensure_dir(File.dirname(spec_path))

        File.write(absorber_path, absorber_template(lex_class, class_name, url_pat))
        File.write(spec_path, absorber_spec_template(lex_class, class_name, url_pat))

        out.success("Created #{absorber_path}")
        out.success("Created #{spec_path}")
      end

      desc 'tool NAME', 'Add a chat tool to the current LEX'
      def tool(name)
        out = formatter
        lex = detect_lex(out)

        tool_path = "lib/legion/extensions/#{lex}/tools/#{name}.rb"
        spec_path = "spec/tools/#{name}_spec.rb"

        ensure_dir(File.dirname(tool_path))
        ensure_dir(File.dirname(spec_path))

        class_name = name.split('_').map(&:capitalize).join
        lex_class = lex.split('_').map(&:capitalize).join

        File.write(tool_path, tool_template(lex, lex_class, name, class_name))
        File.write(spec_path, tool_spec_template(lex, lex_class, name, class_name))

        out.success("Created #{tool_path}")
        out.success("Created #{spec_path}")
      end

      no_commands do # rubocop:disable Metrics/BlockLength
        def formatter
          @formatter ||= Output::Formatter.new(output: cli_output)
        end

        def detect_lex(out)
          pwd = Dir.pwd
          dir_name = File.basename(pwd)
          unless dir_name.start_with?('lex-')
            out.error("Not inside a LEX directory (expected lex-* directory, got '#{dir_name}')")
            out.spacer
            cli_output.puts '  Run this command from inside a LEX project directory:'
            cli_output.puts '    cd lex-myextension'
            cli_output.puts '    legion generate runner my_runner'
            raise SystemExit, 1
          end
          dir_name.sub('lex-', '')
        end

        def ensure_dir(path)
          FileUtils.mkdir_p(path)
        end

        # --- Templates ---

        def runner_template(_lex, lex_class, _name, class_name, functions)
          func_methods = functions.map do |func|
            <<~RUBY.gsub(/^/, '          ')
              def #{func}(**)
                { success: true }
              end
            RUBY
          end.join("\n")

          <<~RUBY
            # frozen_string_literal: true

            module Legion
              module Extensions
                module #{lex_class}
                  module Runners
                    module #{class_name}
                      extend Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined? 'Helpers::Lex'

            #{func_methods}
                    end
                  end
                end
              end
            end
          RUBY
        end

        def runner_spec_template(_lex, lex_class, _name, class_name, functions)
          func_specs = functions.map do |func|
            "  it { is_expected.to respond_to(:#{func}).with_any_keywords }"
          end.join("\n")

          <<~RUBY
            # frozen_string_literal: true

            RSpec.describe Legion::Extensions::#{lex_class}::Runners::#{class_name} do
              subject { described_class }

              it { should be_a Module }
            #{func_specs}
            end
          RUBY
        end

        def actor_template(lex_class:, class_name:, type:, runner_name:, interval:, **) # rubocop:disable Metrics/ParameterLists
          parent = ACTOR_PARENTS[type]
          interval_line = %w[every poll].include?(type) ? "\n        INTERVAL = #{interval}\n" : ''
          runner_class = runner_name.split('_').map(&:capitalize).join

          <<~RUBY
            # frozen_string_literal: true

            module Legion
              module Extensions
                module #{lex_class}
                  module Actors
                    class #{class_name} < #{parent}#{interval_line}
                      include Legion::Extensions::#{lex_class}::Runners::#{runner_class}
                    end
                  end
                end
              end
            end
          RUBY
        end

        def actor_spec_template(lex_class:, class_name:, type:, **)
          parent = ACTOR_PARENTS[type]

          <<~RUBY
            # frozen_string_literal: true

            RSpec.describe Legion::Extensions::#{lex_class}::Actors::#{class_name} do
              it { expect(described_class.ancestors).to include(#{parent}) }
            end
          RUBY
        end

        def exchange_template(_lex, lex_class, _name, class_name)
          <<~RUBY
            # frozen_string_literal: true

            module Legion
              module Extensions
                module #{lex_class}
                  module Transport
                    module Exchanges
                      class #{class_name} < Legion::Transport::Exchange
                      end
                    end
                  end
                end
              end
            end
          RUBY
        end

        def queue_template(_lex, lex_class, _name, class_name)
          <<~RUBY
            # frozen_string_literal: true

            module Legion
              module Extensions
                module #{lex_class}
                  module Transport
                    module Queues
                      class #{class_name} < Legion::Transport::Queue
                      end
                    end
                  end
                end
              end
            end
          RUBY
        end

        def message_template(_lex, lex_class, _name, class_name)
          <<~RUBY
            # frozen_string_literal: true

            module Legion
              module Extensions
                module #{lex_class}
                  module Transport
                    module Messages
                      class #{class_name} < Legion::Transport::Message
                      end
                    end
                  end
                end
              end
            end
          RUBY
        end

        def tool_template(lex, lex_class, _name, class_name)
          tool_snake = class_name.gsub(/([a-z\d])([A-Z])/, '\1_\2').gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').downcase
          <<~RUBY
            # frozen_string_literal: true

            require 'legion/cli/chat/extension_tool'

            module Legion
              module Extensions
                module #{lex_class}
                  module Tools
                    class #{class_name} < Legion::Tools::Base
                      include Legion::CLI::Chat::ExtensionTool

                      tool_name 'legion.#{lex}.#{tool_snake}'
                      description 'TODO: Describe what this tool does'
                      input_schema({
                        type: 'object',
                        properties: {
                          example: { type: 'string', description: 'TODO: Describe this parameter' }
                        },
                        required: ['example']
                      })

                      permission_tier :write

                      def self.call(example:)
                        settings = Legion::Settings[:extensions][:#{lex}] || {}
                        client = Legion::Extensions::#{lex_class}::Client.new(**settings)
                        # TODO: implement
                        text_response('Not yet implemented')
                      rescue StandardError => e
                        error_response(e.message)
                      end
                    end
                  end
                end
              end
            end
          RUBY
        end

        def tool_spec_template(_lex, lex_class, _name, class_name)
          <<~RUBY
            # frozen_string_literal: true

            RSpec.describe Legion::Extensions::#{lex_class}::Tools::#{class_name} do
              subject(:tool) { described_class.new }

              it 'has a description' do
                expect(described_class.description).not_to include('TODO')
              end

              it 'executes successfully' do
                result = tool.execute(example: 'test')
                expect(result).to be_a(String)
              end
            end
          RUBY
        end

        def absorber_template(lex_class, class_name, url_pat)
          escaped_pat = url_pat.inspect
          <<~RUBY
            # frozen_string_literal: true

            module Legion
              module Extensions
                module #{lex_class}
                  module Absorbers
                    class #{class_name} < Legion::Extensions::Absorbers::Base
                      pattern :url, #{escaped_pat}
                      description 'TODO: describe what this absorber handles'

                      def absorb(url: nil, content: nil, metadata: {}, context: {})
                        report_progress(message: 'starting absorption')

                        # TODO: implement content acquisition and processing
                        # absorb_to_knowledge(content: content, tags: ['tag'])

                        report_progress(message: 'done', percent: 100)
                        { success: true }
                      end
                    end
                  end
                end
              end
            end
          RUBY
        end

        def absorber_spec_template(lex_class, class_name, url_pat)
          test_url = url_pat.gsub('*', 'test')
          <<~RUBY
            # frozen_string_literal: true

            RSpec.describe Legion::Extensions::#{lex_class}::Absorbers::#{class_name} do
              describe '.patterns' do
                it 'has registered patterns' do
                  expect(described_class.patterns).not_to be_empty
                end
              end

              describe '#absorb' do
                it 'returns success' do
                  result = described_class.new.absorb(url: 'https://#{test_url}')
                  expect(result[:success]).to be true
                end
              end
            end
          RUBY
        end
      end
    end
  end
end
