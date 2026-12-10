# frozen_string_literal: true

require "securerandom"

module Featurevisor
  # Modules extend evaluation behavior and SDK lifecycle.
  module Modules
    # What the SDK catches from a module's code, or a package's, in every phase: a
    # StandardError, a ScriptError such as NotImplementedError, and a stack overflow.
    # NoMemoryError, a signal such as Interrupt, SystemExit and a throw to an
    # application's own catch pass through, since they stop the work rather than
    # fail one evaluation. A throw with no catch raises UncaughtThrowError, which is
    # caught.
    CAUGHT = [StandardError, ScriptError, SystemStackError].freeze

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
        @observe_evaluation = options[:observe_evaluation] || options[:observeEvaluation]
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

      def observe_evaluation?
        !@observe_evaluation.nil?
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

      # Hands the module an evaluation the caller gets, with :source and :context. What it
      # returns is ignored.
      def call_observe_evaluation(evaluation, options)
        @observe_evaluation&.call(evaluation, options)
      end

      def call_close
        @close.call if @close
      end
    end

    class ModulesManager
      NO_OBSERVERS = [].freeze
      private_constant :NO_OBSERVERS

      # The modules, and those with observe_evaluation alone, each a list replaced whole
      # whenever modules change, so a phase iterates the list it read when it began.
      attr_reader :modules, :observers

      def initialize(options = {})
        # Guards changes to the membership, never held while a module's code runs.
        @membership_mutex = Mutex.new
        assign([])
        @on_change = options[:on_change]
        @on_observer_error = options[:on_observer_error]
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

        if named_twice?(@modules, mod)
          report_duplicate(mod)
          return nil
        end

        begin
          mod.call_setup(@module_api_factory.call(mod)) if @module_api_factory
        rescue *CAUGHT => e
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
        # Replace membership so an active phase keeps its starting list. Under the lock,
        # so modules added or removed on other threads at the same time are all kept, and
        # of two with one name added at once, only the first.
        added = @membership_mutex.synchronize do
          next false if named_twice?(@modules, mod)

          assign(@modules + [mod])
          true
        end
        unless added
          @clear_module_diagnostic_subscriptions.call(mod) if @clear_module_diagnostic_subscriptions
          report_duplicate(mod)
          close_module(mod)
          return nil
        end
        @on_change&.call

        -> { remove(mod) }
      end

      def remove(name_or_module)
        removed = []
        @membership_mutex.synchronize do
          assign(@modules.reject do |mod|
            matches = name_or_module.equal?(mod) || mod.name == name_or_module
            removed << mod if matches
            matches
          end)
        end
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

      # Every module's before_evaluation in registration order, each given what the one
      # before it returned. One that returns no options, nil or anything but a Hash, fails
      # the evaluation as one that raises does, before the next module runs.
      def run_before_evaluation_modules(options)
        @modules.reduce(options) do |result, mod|
          next result unless mod.before_evaluation?

          changed = mod.call_before_evaluation(result)
          raise TypeError, "before_evaluation of #{mod.name || "a module"} returned no options" unless changed.is_a?(Hash)

          changed
        end
      end

      # Every module's after_evaluation in registration order. One that returns no
      # evaluation, nil or anything but a Hash, fails the evaluation as one that raises does.
      def run_after_evaluation_modules(evaluation, options)
        @modules.reduce(evaluation) do |result, mod|
          next result unless mod.after_evaluation?

          changed = mod.call_after_evaluation(result, options)
          raise TypeError, "after_evaluation of #{mod.name || "a module"} returned no evaluation" unless changed.is_a?(Hash)

          changed
        end
      end

      # Hands an evaluation the caller gets to every module with observe_evaluation, in
      # registration order, with its source, application, dependency or bulk, and the
      # context after every before_evaluation. The list is read when observing begins, so
      # a module removed during after_evaluation does not observe. An observer that raises
      # changes nothing, and the ones after it still observe.
      def observe(evaluation, context, source)
        observers = @observers
        return if observers.empty?

        options = { source: source, context: context }.freeze
        observers.each do |mod|
          mod.call_observe_evaluation(evaluation, options)
        rescue *CAUGHT => error
          @on_observer_error&.call(mod, evaluation, error)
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
        closing = @membership_mutex.synchronize { @modules.tap { assign([]) } }
        @on_change&.call unless closing.empty?
        closing.each do |mod|
          @clear_module_diagnostic_subscriptions.call(mod) if @clear_module_diagnostic_subscriptions
          close_module(mod)
        end
      end

      private

      # The list is replaced whole on every change, so the phases are known up front.
      def assign(modules)
        @modules = modules.freeze
        @before_evaluation = modules.any?(&:before_evaluation?)
        @after_evaluation = modules.any?(&:after_evaluation?)
        @bucket_key = modules.any?(&:bucket_key?)
        @bucket_value = modules.any?(&:bucket_value?)
        observers = modules.select(&:observe_evaluation?)
        @observers = observers.empty? ? NO_OBSERVERS : observers.freeze
      end

      def named_twice?(modules, mod)
        mod.name && !mod.name.to_s.empty? && modules.any? { |existing| existing.name == mod.name }
      end

      def report_duplicate(mod)
        report(
          {
            level: "error",
            code: "duplicate_module",
            message: "Duplicate module name",
            module_name: mod.name
          },
          nil
        )
      end

      def close_module(mod)
        mod.call_close
      rescue *CAUGHT => e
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
