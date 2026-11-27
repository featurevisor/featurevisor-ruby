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

    def self.walk(conditions, dependencies, readers)
      case conditions
      when String
        return true if conditions == "*"

        text = conditions.lstrip
        # Conditions written as JSON text, as Core writes them by default. A bare segment key stays a key.
        if text.start_with?("{", "[", "\"")
          parsed = begin
            JSON.parse(text, symbolize_names: true)
          rescue JSON::ParserError
            return false
          end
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
