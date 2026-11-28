# frozen_string_literal: true

require "securerandom"

module Featurevisor
  # Modules extend evaluation behavior and SDK lifecycle.
  module Modules
    class FeaturevisorModule
      attr_reader :id, :name

      def initialize(options = {})
        @id = SecureRandom.uuid
        @name = options[:name]
        @setup = options[:setup]
        @before_evaluation = options[:before_evaluation] || options[:beforeEvaluation]
        @bucket_key = options[:bucket_key]
        @bucket_value = options[:bucket_value]
        @after_evaluation = options[:after_evaluation] || options[:afterEvaluation]
        @close = options[:close]
      end

      def call_setup(api)
        @setup.call(api) if @setup
      end

      # Which evaluation phases the module takes part in. A module without hooks,
      # such as a package's, takes part in none.
      def before_evaluation?
        !@before_evaluation.nil?
      end

      def after_evaluation?
        !@after_evaluation.nil?
      end

      def bucket_key?
        !@bucket_key.nil?
      end

      def bucket_value?
        !@bucket_value.nil?
      end

      def call_before_evaluation(options)
        return options unless @before_evaluation

        @before_evaluation.call(options)
      end

      def call_bucket_key(options)
        return options[:bucket_key] unless @bucket_key

        @bucket_key.call(options)
      end

      def call_bucket_value(options)
        return options[:bucket_value] unless @bucket_value

        @bucket_value.call(options)
      end

      def call_after_evaluation(evaluation, options)
        return evaluation unless @after_evaluation

        @after_evaluation.call(evaluation, options)
      end

      def call_close
        @close.call if @close
      end
    end

    class ModulesManager
      attr_reader :modules

      def initialize(options = {})
        assign([])
        @on_change = options[:on_change]
        @report_diagnostic = options[:report_diagnostic]
        @module_api_factory = options[:module_api_factory]
        @clear_module_diagnostic_subscriptions = options[:clear_module_diagnostic_subscriptions]

        (options[:modules] || []).each do |mod|
          add(mod)
        end
      end

      def add(mod)
        mod = FeaturevisorModule.new(mod) if mod.is_a?(Hash)
        return nil unless mod

        if mod.name && !mod.name.to_s.empty? && @modules.any? { |existing| existing.name == mod.name }
          report(
            {
              level: "error",
              code: "duplicate_module",
              message: "Duplicate module name",
              module_name: mod.name
            },
            nil
          )
          return nil
        end

        begin
          mod.call_setup(@module_api_factory.call(mod)) if @module_api_factory
        rescue => e
          @clear_module_diagnostic_subscriptions.call(mod) if @clear_module_diagnostic_subscriptions
          report(
            {
              level: "error",
              code: "module_setup_error",
              message: "Module setup failed",
              module_name: mod.name,
              original_error: e
            },
            nil
          )
          close_module(mod)
          return nil
        end
        # Replace membership so an active phase keeps its starting list.
        assign(@modules + [mod])
        @on_change&.call

        -> { remove(mod) }
      end

      def remove(name_or_module)
        removed = []
        assign(@modules.reject do |mod|
          matches = name_or_module.equal?(mod) || mod.name == name_or_module
          removed << mod if matches
          matches
        end)
        @on_change&.call unless removed.empty?

        removed.each do |mod|
          @clear_module_diagnostic_subscriptions.call(mod) if @clear_module_diagnostic_subscriptions
          close_module(mod)
        end
      end

      def get_all
        @modules
      end

      # Whether any module takes part in a phase. A getter skips a phase no
      # module takes part in, so a module without hooks costs evaluations nothing.
      def before_evaluation?
        @before_evaluation
      end

      def after_evaluation?
        @after_evaluation
      end

      def bucket_key?
        @bucket_key
      end

      def bucket_value?
        @bucket_value
      end

      def run_before_evaluation_modules(options)
        @modules.reduce(options) do |result, mod|
          mod.call_before_evaluation(result)
        end
      end

      def run_after_evaluation_modules(evaluation, options)
        @modules.reduce(evaluation) do |result, mod|
          mod.call_after_evaluation(result, options)
        end
      end

      def run_bucket_key_modules(options)
        bucket_key = options[:bucket_key]
        @modules.each do |mod|
          bucket_key = mod.call_bucket_key(options.merge(bucket_key: bucket_key))
        end
        bucket_key
      end

      def run_bucket_value_modules(options)
        bucket_value = options[:bucket_value]
        @modules.each do |mod|
          bucket_value = mod.call_bucket_value(options.merge(bucket_value: bucket_value))
        end
        bucket_value
      end

      def close_all
        @on_change&.call unless @modules.empty?
        @modules.each do |mod|
          @clear_module_diagnostic_subscriptions.call(mod) if @clear_module_diagnostic_subscriptions
          close_module(mod)
        end
        assign([])
      end

      private

      # The list is replaced whole on every change, so the phases are known up front.
      def assign(modules)
        @modules = modules
        @before_evaluation = modules.any?(&:before_evaluation?)
        @after_evaluation = modules.any?(&:after_evaluation?)
        @bucket_key = modules.any?(&:bucket_key?)
        @bucket_value = modules.any?(&:bucket_value?)
      end

      def close_module(mod)
        mod.call_close
      rescue => e
        report(
          {
            level: "error",
            code: "module_close_error",
            message: "Module close failed",
            module_name: mod.name,
            original_error: e
          },
          nil
        )
      end

      def report(diagnostic, mod)
        @report_diagnostic.call(diagnostic, mod) if @report_diagnostic
      end
    end
  end
end
