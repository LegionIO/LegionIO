# frozen_string_literal: true

require 'legion/cli/command'

module Legion
  class Cli
    class Cohort < Legion::CLI::Command
      desc 'import :id', 'imports a cohort for usage'
      def import(id)
        say "Importing Cohort #{id}", :green
      end
    end
  end
end
