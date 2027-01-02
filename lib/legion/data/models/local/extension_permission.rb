# frozen_string_literal: true

require 'legion/data/local'

module Legion
  module Data
    module Model
      module Local
        class ExtensionPermission < Legion::Data::Local.model(:extension_permissions)
          include Legion::Logging::Helper
          extend Legion::Data::Model::Local
        end
      end
    end
  end
end
