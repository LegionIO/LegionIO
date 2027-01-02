# frozen_string_literal: true

require 'thor'

module Legion
  class Cli
    class Trigger < Thor
      def self.exit_on_failure?
        true
      end

      desc 'queue', 'used to send a job directly to a worker via Legion::Transport'
      option :extension, type: :string, required: false, desc: 'extension short name'
      option :runner, type: :string, required: false, desc: 'runner short name'
      option :function, type: :string, required: false, desc: 'function short name'
      option :delay, type: :numeric, default: 0, desc: 'how long to wait before running the task'
      def queue(*args)
        require 'legion/service'
        Legion::Service.new(cache: false, crypt: false, extensions: false, log_level: 'error')
        require 'legion/extensions/helpers/task'
        extend Legion::Extensions::Helpers::Task

        response = if options['extension'].is_a? String
                     options[:extension]
                   else
                     ask 'trigger extension?', limited_to: Legion::Data::Model::Extension.map(:name)
                   end
        trigger_extension = Legion::Data::Model::Extension.where(name: response).first
        raise Thor::Error, 'Extension not found' unless trigger_extension

        runners = Legion::Data::Model::Runner.where(extension_id: trigger_extension.values[:id])
        trigger_runner = select_registered_target(records: runners, key: :runner)
        functions = Legion::Data::Model::Function.where(runner_id: trigger_runner.values[:id])
        trigger_function = select_registered_target(records: functions, key: :function)

        say "#{trigger_runner.values[:namespace]}.#{trigger_function.values[:name]} selected as trigger", :green, :italicized
        payload = {}
        auto_opts = {}
        args.each do |arg|
          key, value = arg.split(':', 2)
          auto_opts[key.to_sym] = value
        end

        (Legion::JSON.load(trigger_function.values[:args] || '{}') || {}).each do |arg, required|
          next if %w[args payload opts options].include? arg.to_s

          if auto_opts.key? arg
            payload[arg.to_sym] = auto_opts[arg]
            next
          end
          response = ask "#{required == 'keyreq' ? '[required]' : '[optional]'} #{arg} value:"
          if response.empty? && required == 'keyreq'
            say "Error! #{arg} is required and cannot be empty", :red
            redo
          end
          payload[arg.to_sym] = response unless response.empty?
        end

        target = { extension: trigger_extension, runner: trigger_runner, function: trigger_function }
        task = enqueue_registered_task(target: target, args: payload, delay: options[:delay])
        raise Thor::Error, task[:error] if task[:error]

        if task[:status] == 'delayed'
          say "Task: #{task[:task_id]} is queued and will be run in #{task[:delay]}s"
          return true
        end

        say "Task: #{task[:task_id]} was queued"
      end

      default_task :queue

      private

      def select_registered_target(records:, key:)
        if !options[key] && records.one?
          record = records.first
          say "Auto selecting #{record.values[:name]} since it is the only option for #{key}s"
          return record
        end

        name = options[key] || ask("trigger #{key}?", limited_to: records.map(:name))
        records.where(name: name).first || raise(Thor::Error, "#{key.to_s.capitalize} not found")
      end
    end
  end
end
