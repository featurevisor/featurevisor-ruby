# frozen_string_literal: true

require "json"

module Featurevisor
  # A package's conditions, such as a schema mutation's, as Core writes them.
  # Groups, JSON text and leaves only the package knows, such as input, are
  # answered here, and every other leaf by the instance's engine, in one
  # dependency session whose feature and variable leaves read as dependencies of
  # the package's entry.
  module PackageConditions
    OWN_LEAVES = %i[attribute variable feature].freeze
    private_constant :OWN_LEAVES

    def self.match(instance, conditions, context, options, mod)
      options ||= {}
      type = (options[:type] || options["type"] || mod&.name || "package").to_s
      key = options[:key] || options["key"]
      readers = (options[:readers] || options["readers"] || {}).transform_keys(&:to_s)
      dependencies = instance.send(:get_evaluation_dependencies, context || {})
      session = dependencies[:__featurevisor_session] ||= EvaluationSession.new
      session.run({ type: type, __featurevisor_entry_key: key }) { walk(conditions, dependencies, readers) }
    rescue StandardError, SystemStackError => error
      instance.send(:report_diagnostic, {
        level: "error",
        code: "evaluation_error",
        message: "matchConditions failed",
        original_error: error,
        details: { type: type, key: key }.compact
      }, mod)
      false
    end

    # What a package evaluation's block reads with: the context after every
    # module's before_evaluation, as a getter's conditions see it, and conditions
    # answered with it in the evaluation's one dependency session.
    class Scope
      attr_reader :context

      def initialize(context, match)
        @context = context
        @match = match
      end

      # Answers conditions as the module API's match_conditions does, with readers
      # for leaves only the package knows, such as input.
      def match_conditions(conditions, readers = {})
        @match.call(conditions, readers)
      end
    end

    def self.evaluate(instance, request, mod)
      request ||= {}
      type = (request[:type] || request["type"]).to_s
      key = request[:key] || request["key"]
      details = { type: type, key: key }.compact
      dependencies = instance.send(:get_evaluation_dependencies, request[:context] || request["context"] || {})
      session = dependencies[:__featurevisor_session] ||= EvaluationSession.new
      # One session for every condition the package answers in this evaluation.
      session.run({ type: type, __featurevisor_entry_key: key }) do
        options = dependencies.merge(type: type, key: key)
        evaluated = before_modules(instance, options, mod, details)
        match = lambda do |conditions, readers|
          walk(conditions, evaluated, (readers || {}).transform_keys(&:to_s))
        rescue StandardError, SystemStackError => error
          report(instance, error, details, mod, "matchConditions failed")
          false
        end
        yield Scope.new(evaluated[:context], match)
      end
    end

    # Every module's before_evaluation in registration order, as a getter runs them,
    # keeping the private options and the sticky sources they would otherwise lose.
    def self.before_modules(instance, options, mod, details)
      modules_manager = options[:modules_manager]
      return options unless modules_manager&.before_evaluation?

      private_options = options.select { |name, _| Evaluate.private_evaluation_option?(name) }
      public_options = options.reject { |name, _| Evaluate.private_evaluation_option?(name) }
      evaluated = modules_manager.run_before_evaluation_modules(public_options)
      evaluated = evaluated.reject { |name, _| Evaluate.private_evaluation_option?(name) }.merge(private_options)
      { sticky: :__featurevisor_sticky_features_source,
        sticky_variables: :__featurevisor_sticky_variables_source }.each do |field, source|
        next if evaluated[field].equal?(options[field])

        replacement = evaluated[field]
        evaluated[source] = -> { replacement }
      end
      evaluated
    rescue StandardError => error
      report(instance, error, details, mod, "beforeEvaluation failed")
      options
    end
    private_class_method :before_modules

    def self.report(instance, error, details, mod, message)
      instance.send(:report_diagnostic, {
        level: "error",
        code: "evaluation_error",
        message: message,
        original_error: error,
        details: details
      }, mod)
    end
    private_class_method :report

    # JSON text parsed once per text for the current datafile. Text that does not
    # parse is reported on every call, as JavaScript does, and never kept.
    def self.parsed_text(conditions, text, dependencies)
      cache = dependencies[:datafile].respond_to?(:package_conditions) ? dependencies[:datafile].package_conditions : nil
      return cache[conditions] if cache&.key?(conditions)

      # Frozen, since every later call shares it.
      parsed = JSON.parse(text, symbolize_names: true, freeze: true)
      if cache
        # Text a package makes up at run time cannot grow the cache without bound.
        cache.clear if cache.size >= 1000
        cache[conditions] = parsed
      end
      parsed
    rescue JSON::ParserError => error
      dependencies[:__featurevisor_instance]&.send(:report_diagnostic, {
        level: "error",
        code: "conditions_parse_error",
        message: "Error parsing conditions",
        original_error: error,
        details: { conditions: conditions }
      })
      nil
    end
    private_class_method :parsed_text

    def self.walk(conditions, dependencies, readers)
      case conditions
      when String
        return true if conditions == "*"

        text = conditions.lstrip
        # Conditions written as JSON text, as Core writes them by default. A bare segment key stays a key.
        if text.start_with?("{", "[", "\"")
          parsed = parsed_text(conditions, text, dependencies)
          return false if parsed.nil?

          return walk(parsed, dependencies, readers)
        end
        UnifiedConditions.matches?(conditions, dependencies)
      when Array
        !conditions.empty? && conditions.all? { |child| walk(child, dependencies, readers) }
      when Hash
        leaf = conditions.transform_keys(&:to_sym)
        return UnifiedConditions.matches?(symbolize(leaf), dependencies) if OWN_LEAVES.any? { |name| leaf.key?(name) }

        # A leaf only a package knows, such as input, is read through the package's reader.
        kind = leaf.keys.find { |name| readers.key?(name.to_s) }
        return reader_leaf(leaf, kind, readers, dependencies) if kind

        %i[and or not].each do |group|
          next unless leaf.key?(group)

          children = leaf[group]
          return false unless children.is_a?(Array) && !children.empty?
          return children.any? { |child| walk(child, dependencies, readers) } if group == :or

          result = children.all? { |child| walk(child, dependencies, readers) }
          return group == :not ? !result : result
        end
        false
      else
        false
      end
    end
    private_class_method :walk

    def self.reader_leaf(leaf, kind, readers, dependencies)
      operator = leaf[:operator]
      return false unless operator.is_a?(String)

      # value is always a value. valueFrom reads the other side, such as another input.
      missing = Conditions.missing_value
      compared = leaf.key?(:value) ? leaf[:value] : missing
      if leaf.key?(:valueFrom)
        source = leaf[:valueFrom]
        other = source.is_a?(Hash) ? source.keys.find { |name| readers.key?(name.to_s) } : nil
        # A source no reader answers matches nothing, and a pattern read from a value is one nobody reviewed, so it never runs.
        return false if other.nil? || operator.end_with?("atches")

        compared = readers[other.to_s].call(source[other].to_s)
      end
      read = readers[kind.to_s].call(leaf[kind].to_s)
      if compared.equal?(missing)
        # Without a value to compare, JavaScript compares with undefined, which only an absent read equals.
        return read.equal?(missing) if operator == "equals"
        return !read.equal?(missing) if operator == "notEquals"

        compared = nil
      end
      condition = { operator: operator, value: compared }
      condition[:regexFlags] = leaf[:regexFlags] if leaf[:regexFlags].is_a?(String)
      Conditions.value_is_matched(read, condition, dependencies[:datafile].method(:get_regex))
    end
    private_class_method :reader_leaf

    def self.symbolize(value)
      case value
      when Hash then value.each_with_object({}) { |(key, item), result| result[key.to_sym] = symbolize(item) }
      when Array then value.map { |item| symbolize(item) }
      else value
      end
    end
    private_class_method :symbolize
  end
end
