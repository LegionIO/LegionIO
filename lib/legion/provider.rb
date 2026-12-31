# frozen_string_literal: true

require 'tsort'
require 'timeout'
require 'legion/logging/helper'
require 'legion/readiness'

module Legion
  class Provider
    include Legion::Logging::Helper

    class CyclicDependencyError < StandardError; end
    class MissingDependencyError < StandardError; end
    class RegistrationConflictError < StandardError; end

    class << self
      def provides(name = nil)
        if name
          @provides = name.to_sym
          Legion::Provider::Registry.register(self)
        end
        @provides
      end

      def depends_on(*deps)
        if deps.any?
          @depends_on = deps.map(&:to_sym)
        else
          @depends_on || []
        end
      end

      def adapters(mapping = nil)
        if mapping
          @adapters = mapping
        else
          @adapters || {}
        end
      end
    end

    attr_reader :mode

    def initialize(mode: :full)
      @mode = mode
    end

    def select_adapter(mode)
      @mode = mode
      adapter_path = self.class.adapters[mode]
      require adapter_path if adapter_path
    end

    def boot
      raise NotImplementedError, "#{self.class}#boot must be implemented"
    end

    def shutdown
      # default no-op
    end

    def ready?(**) = true

    def after_extensions(**) = nil

    def prepare_shutdown(**) = true

    def after_extensions_shutdown(**) = true

    def name
      self.class.provides
    end
  end

  class Provider
    module Registry
      class << self
        include TSort
        include Legion::Logging::Helper

        def providers
          @providers ||= {}
        end

        def register(provider_class)
          key = provider_class.provides
          return unless key

          raise Legion::Provider::RegistrationConflictError, "provider :#{key} already has a module owner" if module_entry?(entry: providers[key])

          providers[key] = provider_class
        end

        def register_module(name:, owner:, depends_on: [], **)
          raise ArgumentError, 'owner must be a module' unless owner.instance_of?(Module)

          key = name.to_sym
          entry = { type: :module, owner: owner, depends_on: depends_on.map(&:to_sym).uniq.freeze }.freeze
          existing = providers[key]
          raise Legion::Provider::RegistrationConflictError, "provider :#{key} already has a different owner" if existing && existing != entry

          providers[key] ||= entry
        end

        def boot_order(selected: nil, **)
          ordered_keys(entries: providers.dup, selected: selected)
        end

        def pending_rollback(**)
          (@pending_rollback || []).dup.freeze
        end

        def boot!(mode: :full, timeout: 30, selected: nil, **)
          resume_rollback!
          entries = providers.dup
          booted = []
          ordered_keys(entries: entries, selected: selected).each do |key|
            entry = entries.fetch(key)
            owner = instantiate_owner(entry: entry, mode: mode)
            boot_records[owner] = { name: key, depends_on: dependencies(entry: entry).dup.freeze }.freeze
            completed_phases.each_value { |completed| completed.delete(owner) }
            booted << owner
            if module_entry?(entry: entry)
              owner.boot(mode: mode)
            else
              Timeout.timeout(timeout) { owner.boot }
            end
            raise Legion::Provider::MissingDependencyError, "provider :#{key} is not ready" unless owner.ready?

            Legion::Readiness.mark_ready(key)
          rescue Timeout::Error => e
            rollback_boot!(instances: booted)
            raise Legion::Provider::MissingDependencyError, "provider :#{key} timed out during boot: #{e.message}"
          rescue StandardError, NotImplementedError
            rollback_boot!(instances: booted)
            raise
          end
          booted
        end

        def shutdown!(instances)
          settled = run_shutdown_phase(instances: instances, phase: :shutdown)
          @pending_rollback = nil if settled && @pending_rollback&.all? { |owner| completed_phases.fetch(:shutdown, {}).key?(owner) }
          settled ? instances : false
        end

        def after_extensions!(instances:, **)
          results = instances.map do |owner|
            result = owner.after_extensions(**)
            Legion::Readiness.mark_not_ready(boot_records.fetch(owner).fetch(:name)) if result == false
            result
          end
          !results.include?(false)
        end

        def prepare_shutdown!(instances:, **)
          run_shutdown_phase(instances: instances, phase: :prepare_shutdown, **)
        end

        def after_extensions_shutdown!(instances:, **)
          run_shutdown_phase(instances: instances, phase: :after_extensions_shutdown, **)
        end

        def reset!
          @providers = {}
          @boot_records = {}
          @completed_phases = {}
          @pending_rollback = nil
          @providers
        end

        private

        def tsort_each_node(&)
          providers.each_key(&)
        end

        def tsort_each_child(node, &)
          entry = providers[node]
          return unless entry

          dependencies(entry: entry).each(&)
        end

        def module_entry?(entry: nil, **)
          entry.is_a?(Hash) && entry[:type] == :module
        end

        def dependencies(entry:)
          module_entry?(entry: entry) ? entry.fetch(:depends_on) : entry.depends_on
        end

        def ordered_keys(entries:, selected:)
          keys = selected.nil? ? entries.reject { |_, entry| module_entry?(entry: entry) }.keys : selected.map(&:to_sym).uniq
          keys.each do |key|
            raise Legion::Provider::MissingDependencyError, "provider :#{key} is not registered" unless entries.key?(key)
          end
          entries.size.times do |index|
            key = keys[index]
            break unless key

            entry = entries[key]
            raise Legion::Provider::MissingDependencyError, "provider :#{key} is not registered" unless entry

            dependencies(entry: entry).each do |dependency|
              raise Legion::Provider::MissingDependencyError, "provider :#{dependency} is not registered" unless entries.key?(dependency)

              keys << dependency unless keys.include?(dependency)
            end
          end
          TSort.tsort(keys.method(:each), ->(key, &block) { dependencies(entry: entries.fetch(key)).each(&block) })
        rescue TSort::Cyclic => e
          raise Legion::Provider::CyclicDependencyError, "cyclic dependency detected: #{e.message}"
        end

        def instantiate_owner(entry:, mode:)
          return entry.fetch(:owner) if module_entry?(entry: entry)

          instance = entry.new(mode: mode)
          instance.select_adapter(mode)
          instance
        end

        def boot_records
          @boot_records ||= {}
        end

        def completed_phases
          @completed_phases ||= {}
        end

        def rollback_boot!(instances:)
          @pending_rollback = instances.dup.freeze
          shutdown!(instances)
        end

        def resume_rollback!
          return if pending_rollback.empty?
          return unless shutdown!(pending_rollback) == false

          raise Legion::Provider::MissingDependencyError, 'provider rollback is still pending'
        end

        def shutdown_pending?(phase:, result:)
          result == false || (phase == :shutdown && result.is_a?(Hash) && result[:stopped] == false)
        end

        def run_shutdown_phase(instances:, phase:, **)
          completed = completed_phases[phase] ||= {}
          records = instances.to_h do |owner|
            [owner, boot_records[owner] || { name: owner.name.to_sym, depends_on: [] }]
          end
          blocked = []
          settled = true
          instances.reverse_each do |owner|
            next if completed[owner]

            record = records.fetch(owner)
            if blocked.include?(record.fetch(:name))
              settled = false
              next
            end
            result = phase == :shutdown ? owner.shutdown : owner.public_send(phase, **)
            if shutdown_pending?(phase: phase, result: result)
              settled = false
              blocked.concat(protected_dependencies(record: record, records: records))
              next
            end
            completed[owner] = true
            Legion::Readiness.mark_not_ready(record.fetch(:name)) if phase == :shutdown
          rescue FrozenError
            raise
          rescue IOError, SystemCallError, RuntimeError => e
            handle_exception(e, level: :warn, operation: :provider_shutdown, provider: record.fetch(:name), phase: phase)
            settled = false
            blocked.concat(protected_dependencies(record: record, records: records))
          end
          settled
        end

        def protected_dependencies(record:, records:)
          names = record.fetch(:depends_on).dup
          records.size.times do |index|
            name = names[index]
            break unless name

            dependency = records.values.find { |entry| entry[:name] == name }
            dependency&.fetch(:depends_on)&.each { |key| names << key unless names.include?(key) }
          end
          names
        end
      end
    end
  end
end
