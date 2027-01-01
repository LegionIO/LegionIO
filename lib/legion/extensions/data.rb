# frozen_string_literal: true

require 'legion/extensions/data/migrator'
require 'legion/extensions/data/model'

module Legion
  module Extensions
    module Data
      include Legion::Extensions::Helpers::Data
      include Legion::Extensions::Helpers::Logger

      def build
        @models = []
        @migrations = []
        if Dir[File.expand_path("#{data_path}/migrations/*.rb")].any?
          log.debug('Has migrations, checking status')
          run
        end

        models = Dir[File.expand_path("#{data_path}/models/*.rb")]
        if models.any?
          log.debug('Including LEX models')
          models.each do |file|
            require file
          end

          models_class.constants.each do |name|
            model = models_class.const_get(name)
            Legion::Data::Models.bind_model(model: model)
            model.extend Legion::Extensions::Data::Model
          end
        end

        true
      end

      def extension_model
        Legion::Data::Model::Extension[namespace: lex_class.to_s]
      end

      def schema_version
        extension_model.values[:schema_version]
      end

      def migrations_path
        "#{data_path}/migrations/"
      end

      def migrate_class
        Legion::Extensions::Data::Migrator.new(migrations_path, lex_class.to_s, lex_name)
      end

      def run
        return true if migrate_class.is_current?

        log.debug('Running LEX schema migrator')
        Legion::Data::Migration.migrate_extension(path: migrations_path, namespace: lex_class.to_s, name: lex_name)
        extension_model
      end
    end
  end
end
