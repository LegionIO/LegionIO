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
        if @model_database && !@model_database.equal?(data_connection) && !Legion::Data::Model::Extension.db.equal?(data_connection)
          raise Sequel::Error, 'Cannot migrate an extension against a different database from its shared catalog'
        end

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
            rebind_model(model: model) if @model_database && !@model_database.equal?(data_connection)
            model.extend Legion::Extensions::Data::Model
          end
        end

        @model_database = data_connection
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
        return @migrate_class if @migrate_class && @migrate_class.db.equal?(data_connection)

        @migrate_class = Legion::Extensions::Data::Migrator.new(migrations_path, lex_class.to_s, lex_name)
      end

      def run
        return true if migrate_class.is_current?

        log.debug('Running LEX schema migrator')
        results = migrate_class.run
        extension_model.update(schema_version: results)
      end

      private

      # Requiring a model again does not evaluate its declaration. Its
      # replacement table becomes available only after this LEX migrates.
      def rebind_model(model:)
        return unless model.is_a?(Class) && model < Sequel::Model && model.has_dataset?
        return unless model.db.equal?(@model_database)

        model.set_dataset(data_connection.dataset.clone(model.dataset.opts))
        model.all_association_reflections.each { |reflection| reflection[:cache]&.clear }
      end
    end
  end
end
