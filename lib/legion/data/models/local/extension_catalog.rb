# frozen_string_literal: true

require 'legion/data/local'

module Legion
  module Data
    module Model
      module Local
        class ExtensionCatalog < Legion::Data::Local.model(:extension_catalog)
          include Legion::Logging::Helper
          extend Legion::Data::Model::Local
        end
      end
    end
  end
end
