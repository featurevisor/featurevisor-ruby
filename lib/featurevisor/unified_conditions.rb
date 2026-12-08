# frozen_string_literal: true

module Featurevisor
  # The one condition engine, for flags, variables and a package's own conditions.
  module UnifiedConditions
    MISSING = Conditions.missing_value
    # Options a feature leaf's own evaluation never takes from the evaluation that reads it.
    # A package's entry key stays with the package.
    NOT_INHERITED = %i[
      feature_key variable_key default_variable_value default_variation_value key __featurevisor_entry_key
    ].freeze
    private_constant :MISSING, :NOT_INHERITED

    def self.matches?(conditions, options)
      match(conditions, options)
    rescue Normalize::ParseFailure
      false
    end

    def self.match(conditions, options)
      raise Normalize::ParseFailure if conditions.is_a?(Normalize::InvalidConditions)
      return true if conditions == "*"
      if conditions.is_a?(String)
        datafile = options[:__featurevisor_datafile_source]&.call || options[:datafile]
        segment = datafile.get_segment(conditions)
        return false unless segment
        raise Normalize::ParseFailure if segment[:conditions].is_a?(Normalize::InvalidConditions)
        if datafile.attribute_only_conditions?(segment[:conditions])
          return datafile.all_conditions_are_matched(segment[:conditions], options[:context])
        end
        session = options[:__featurevisor_session] ||= EvaluationSession.new
        return session.segment(conditions) { match(segment[:conditions], options) }
      end
      if conditions.is_a?(Array)
        return !conditions.empty? && conditions.all? { |child| match(child, options) }
      end
      return false unless conditions.is_a?(Hash)

      # Attributes first: after the unknown check nothing else sits beside one.
      if conditions.key?(:attribute)
        from = conditions[:valueFrom]
        # Two attributes compared need only the context. Anything else on the other
        # side is read through the dependency session.
        if from.nil? || (from.is_a?(Hash) && from[:attribute].is_a?(String))
          return options[:datafile].all_conditions_are_matched(conditions, options[:context])
        end

        return comparison_matches?(conditions, options)
      end
      if conditions.key?(:variable)
        return comparison_matches?(conditions, options) if conditions.key?(:valueFrom)

        begin
          return options[:__featurevisor_instance].send(:variable_condition_matches?, conditions, options)
        rescue RequirementError
          raise
        rescue => error
          raise RequirementError, error.message
        end
      end
      if conditions.key?(:feature)
        clean = options.reject { |key, _| NOT_INHERITED.include?(key) }
        clean = clean.merge(__featurevisor_prerequisite: true, dependency_purpose: "condition")
        flag = Evaluate.evaluate_with_modules(clean.merge(type: "flag", feature_key: conditions[:feature]))
        enabled = conditions[:enabled].nil? ? true : conditions[:enabled]
        return false unless (flag[:enabled] == true) == enabled
        return true unless conditions.key?(:variation)
        variation = Evaluate.evaluate_with_modules(clean.merge(type: "variation", feature_key: conditions[:feature]))
        value = variation.key?(:variation_value) ? variation[:variation_value] : variation.dig(:variation, :value)
        return value == conditions[:variation]
      end
      %i[and or not].each do |group|
        next unless conditions[group].is_a?(Array)
        children = conditions[group]
        return false if children.empty?
        return children.any? { |child| match(child, options) } if group == :or
        result = children.all? { |child| match(child, options) }
        return group == :not ? !result : result
      end
      false
    end
    private_class_method :match

    # An attribute, a variable or a feature's variable compared with what its
    # valueFrom reads, with the safe rule for a missing side. Nothing on the other
    # side is read when the left side is missing, since nothing can match.
    def self.comparison_matches?(leaf, options)
      value = read(leaf, options)
      return false if value.equal?(MISSING)

      Conditions.reads_are_matched(value, read(leaf[:valueFrom], options), leaf[:operator])
    rescue RequirementError
      raise
    rescue => error
      raise RequirementError, error.message
    end
    private_class_method :comparison_matches?

    # What one side of a comparison reads: an attribute from the context, or a
    # global or feature's variable through the dependency session, with its compiled
    # path. A variable with no value reads as MISSING, as does a path that finds nothing.
    def self.read(source, options)
      return MISSING unless source.is_a?(Hash)

      attribute = source[:attribute]
      return Conditions.get_value_with_presence(options[:context], attribute) if attribute.is_a?(String)

      return MISSING unless source[:variable].is_a?(String)

      options[:__featurevisor_instance].send(:read_variable, source, options)
    end
    private_class_method :read

    def self.attribute_only?(conditions)
      case conditions
      when Array
        conditions.all? { |child| attribute_only?(child) }
      when Hash
        return false if conditions.is_a?(Normalize::InvalidConditions)
        if conditions.key?(:attribute)
          # A comparison whose other side reads a variable or a feature needs the dependency session.
          from = conditions[:valueFrom]
          return from.nil? || (from.is_a?(Hash) && from[:attribute].is_a?(String))
        end
        return false if conditions.key?(:feature) || conditions.key?(:variable)
        group = %i[and or not].find { |name| conditions.key?(name) }
        group.nil? || attribute_only?(conditions[group])
      else
        false
      end
    end
    private_class_method :attribute_only?
  end
end
