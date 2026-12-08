# frozen_string_literal: true

module Featurevisor
  # The one condition engine, for flags, variables and a package's own conditions.
  module UnifiedConditions
    MISSING = Conditions.missing_value
    # Options a feature leaf's own evaluation never takes from the evaluation that reads it.
    # A package's entry key and readers stay with the package.
    NOT_INHERITED = %i[
      feature_key variable_key default_variable_value default_variation_value key
      __featurevisor_entry_key __featurevisor_readers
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
      # A leaf only a package knows, such as input, is read through the package's
      # reader. The unknown check leaves one reader's key per leaf, so walking the
      # readers, of which there are few, finds it.
      readers = options[:__featurevisor_readers]
      readers&.each_key do |name|
        return reader_leaf_matches?(conditions, name, readers, options) if conditions.key?(name)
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

      Conditions.send(:reads_are_matched, value, read(leaf[:valueFrom], options), leaf[:operator])
    rescue RequirementError
      raise
    rescue => error
      raise RequirementError, error.message
    end
    private_class_method :comparison_matches?

    # What one side of a comparison reads: an attribute from the context, a key a
    # package's reader answers, or a global or feature's variable through the
    # dependency session, with its compiled path. A variable with no value reads as
    # MISSING, as does a path that finds nothing.
    def self.read(source, options)
      return MISSING unless source.is_a?(Hash)

      attribute = source[:attribute]
      return Conditions.send(:get_value_with_presence, options[:context], attribute) if attribute.is_a?(String)

      readers = options[:__featurevisor_readers]
      readers&.each { |name, reader| return reader.call(source[name].to_s) if source.key?(name) }
      return MISSING unless source[:variable].is_a?(String)

      options[:__featurevisor_instance].send(:read_variable, source, options)
    end
    private_class_method :read

    # A leaf a package's reader answers, compared with a value or what its valueFrom reads.
    def self.reader_leaf_matches?(leaf, kind, readers, options)
      operator = leaf[:operator]
      return false unless operator.is_a?(String)

      actual = readers[kind].call(leaf[kind].to_s)
      # value is always a value. Without one, JavaScript compares with undefined.
      unless leaf.key?(:valueFrom)
        return value_or_nothing_matches?(actual, operator, leaf.key?(:value) ? leaf[:value] : MISSING,
                                         leaf[:regexFlags], options)
      end

      # valueFrom reads the other side, such as another input.
      source = leaf[:valueFrom]
      other = nil
      readers.each_key do |name|
        if source.key?(name)
          other = name
          break
        end
      end
      if other.nil?
        # An attribute, a variable or a feature's variable is read as any comparison
        # reads them, with the safe rule for a missing side.
        begin
          return Conditions.send(:reads_are_matched, actual, actual.equal?(MISSING) ? MISSING : read(source, options), operator)
        rescue RequirementError
          raise
        rescue => error
          raise RequirementError, error.message
        end
      end
      # Two of a package's reads keep the answers they have had since 4.14. A pattern
      # read from a value is one nobody reviewed, so it never runs.
      return false if operator.end_with?("atches")

      value_or_nothing_matches?(actual, operator, readers[other].call(source[other].to_s), nil, options)
    end
    private_class_method :reader_leaf_matches?

    # A package's read compared with a value that may be MISSING, as JavaScript
    # compares with undefined: equals matches only an absent read, notEquals only a
    # present one, null included, includes and notIncludes find nothing to look
    # for, and every other operator compares with null.
    def self.value_or_nothing_matches?(actual, operator, value, regex_flags, options)
      if value.equal?(MISSING)
        return actual.equal?(MISSING) if operator == "equals"
        return !actual.equal?(MISSING) if operator == "notEquals"
        return false if operator == "includes" || operator == "notIncludes"

        value = nil
      end
      Conditions.send(:compare, actual, operator, value, regex_flags.is_a?(String) ? regex_flags : nil,
                      options[:datafile].regex_getter)
    end
    private_class_method :value_or_nothing_matches?

    TEXT_GROUPS = %w[and or not].freeze
    private_constant :TEXT_GROUPS

    # Conditions a package gives as hashes with text keys, as JSON.parse leaves them,
    # matched as the package holds them, with no copy made per call. Answers as match
    # answers the same conditions with symbol keys, which a test holds it to. Segment
    # keys, "*" and other values that are not hashes go to match as they are. A
    # feature or variable leaf, which evaluates a definition anyway, is matched as a
    # copy with symbol keys, made from its values on this call.
    def self.text_matches?(conditions, options)
      text_match(conditions, options)
    rescue Normalize::ParseFailure
      false
    end

    def self.text_match(conditions, options)
      if conditions.is_a?(Array)
        return !conditions.empty? && conditions.all? { |child| text_match(child, options) }
      end
      return match(conditions, options) unless conditions.is_a?(Hash)

      if conditions.key?("attribute")
        from = conditions["valueFrom"]
        if from.nil? || (from.is_a?(Hash) && from["attribute"].is_a?(String))
          return options[:datafile].all_conditions_are_matched(conditions, options[:context])
        end

        return text_comparison_matches?(conditions, options)
      end
      return match(symbol_keys(conditions), options) if conditions.key?("variable") || conditions.key?("feature")

      TEXT_GROUPS.each do |group|
        children = conditions[group]
        next unless children.is_a?(Array)
        return false if children.empty?
        return children.any? { |child| text_match(child, options) } if group == "or"

        result = children.all? { |child| text_match(child, options) }
        return group == "not" ? !result : result
      end
      readers = options[:__featurevisor_readers]
      readers&.each_key do |name|
        return text_reader_leaf_matches?(conditions, name, readers, options) if conditions.key?(name.name)
      end
      false
    end
    private_class_method :text_match

    # An attribute compared with what its valueFrom reads, a reader's key or a
    # variable, as comparison_matches? compares them.
    def self.text_comparison_matches?(leaf, options)
      value = text_read(leaf, options)
      return false if value.equal?(MISSING)

      Conditions.send(:reads_are_matched, value, text_read(leaf["valueFrom"], options), leaf["operator"])
    rescue RequirementError
      raise
    rescue => error
      raise RequirementError, error.message
    end
    private_class_method :text_comparison_matches?

    # What a valueFrom with text keys reads, as read reads one with symbol keys.
    def self.text_read(source, options)
      return MISSING unless source.is_a?(Hash)

      attribute = source["attribute"]
      return Conditions.send(:get_value_with_presence, options[:context], attribute) if attribute.is_a?(String)

      readers = options[:__featurevisor_readers]
      readers&.each { |name, reader| return reader.call(source[name.name].to_s) if source.key?(name.name) }
      return MISSING unless source["variable"].is_a?(String)

      options[:__featurevisor_instance].send(:read_variable, symbol_keys(source), options)
    end
    private_class_method :text_read

    # A reader's leaf with text keys, as reader_leaf_matches? answers one with symbol keys.
    def self.text_reader_leaf_matches?(leaf, kind, readers, options)
      operator = leaf["operator"]
      return false unless operator.is_a?(String)

      actual = readers[kind].call(leaf[kind.name].to_s)
      unless leaf.key?("valueFrom")
        return value_or_nothing_matches?(actual, operator, leaf.key?("value") ? leaf["value"] : MISSING,
                                         leaf["regexFlags"], options)
      end

      source = leaf["valueFrom"]
      other = nil
      readers.each_key do |name|
        if source.key?(name.name)
          other = name
          break
        end
      end
      if other.nil?
        begin
          return Conditions.send(:reads_are_matched, actual, actual.equal?(MISSING) ? MISSING : text_read(source, options), operator)
        rescue RequirementError
          raise
        rescue => error
          raise RequirementError, error.message
        end
      end
      return false if operator.end_with?("atches")

      value_or_nothing_matches?(actual, operator, readers[other].call(source[other.name].to_s), nil, options)
    end
    private_class_method :text_reader_leaf_matches?

    # A copy with symbol keys of a leaf and what it holds, made from its values now.
    def self.symbol_keys(value)
      case value
      when Hash
        result = {}
        value.each_pair { |key, item| result[key.to_sym] = Hash === item || Array === item ? symbol_keys(item) : item }
        result
      when Array then value.map { |item| Hash === item || Array === item ? symbol_keys(item) : item }
      else value
      end
    end
    private_class_method :symbol_keys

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
