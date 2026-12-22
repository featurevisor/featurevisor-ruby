# frozen_string_literal: true

require "date"
require "time"

module Featurevisor
  # Conditions module for evaluating feature flags and segments
  module Conditions
    MISSING = Object.new.freeze
    private_constant :MISSING

    # Get value from context object using dot notation path
    # @param obj [Hash] Context object
    # @param path [String] Dot-separated path to the value
    # @return [Object, nil] Value at the path or nil if not found
    def self.get_value_from_context(obj, path)
      return nil if obj.nil? || path.nil?

      value = get_value_with_presence(obj, path)
      value.equal?(MISSING) ? nil : value
    end

    # What a context holds at a dot separated path, or MISSING, telling an absent
    # attribute from a null one in one walk. Both sides of a comparison read
    # attributes through it, the engine with send, as it is not public.
    def self.get_value_with_presence(obj, path)
      return MISSING unless obj.is_a?(Hash) && path.is_a?(String)

      # Most attributes are direct keys. Avoid allocating a path array for
      # every condition while retaining the existing nested path behaviour.
      unless path.empty? || path.include?(".")
        symbol = path.to_sym
        return obj[symbol] if obj.key?(symbol)
        return obj[path] if obj.key?(path)

        return MISSING
      end

      path.split(".").reduce(obj) do |current, key|
        break MISSING unless current.is_a?(Hash)

        if current.key?(key.to_sym)
          current[key.to_sym]
        elsif current.key?(key)
          current[key]
        else
          break MISSING
        end
      end
    end
    private_class_method :get_value_with_presence

    # A number as JavaScript reads it, a double, so integers above 2^53 compare as JavaScript compares them.
    def self.binary64(number)
      number.to_f
    end

    def self.strict_equal?(left, right)
      return true if left.nil? && right.nil?
      return binary64(left) == binary64(right) if left.is_a?(Numeric) && right.is_a?(Numeric)
      return left == right if left.is_a?(String) && right.is_a?(String)
      return left == right if (left == true || left == false) && (right == true || right == false)

      false
    end
    private_class_method :strict_equal?

    def self.missing_value
      MISSING
    end

    # A value, or MISSING, compared with a condition's operator, value and regexFlags.
    def self.value_is_matched(raw_value, condition, get_regex)
      operator = condition.key?(:operator) ? condition[:operator] : condition["operator"]
      value = condition.key?(:value) ? condition[:value] : condition["value"]
      regex_flags = condition[:regexFlags] || condition["regexFlags"]
      compare(raw_value, operator, value, regex_flags, get_regex)
    end

    # Operators that match when only the other side of a comparison is missing.
    NEGATIVES = %w[notEquals notIn notIncludes notIncludesAny notContains semverNotEquals].to_h { |name| [name, true] }.freeze
    # Patterns, which never read their pattern, and operators that take no value,
    # which never compare with a read.
    NO_READ = %w[matches notMatches exists notExists isNull notNull empty notEmpty].to_h { |name| [name, true] }.freeze
    NO_PATTERN = ->(_pattern, _flags) { raise ArgumentError, "a pattern is never read" }
    private_constant :NEGATIVES, :NO_READ, :NO_PATTERN

    # Compares two reads, the left side and what valueFrom reads, either of which
    # may be MISSING. A missing side follows one safe rule: no operator matches a
    # missing left side, and with only the other side missing, each negative
    # operator matches as the complement of its positive one. Patterns are never
    # read, and operators that take no value never compare with a read.
    def self.reads_are_matched(value, other, operator)
      return false if value.equal?(MISSING) || !operator.is_a?(String) || NO_READ.key?(operator)
      return NEGATIVES.key?(operator) if other.equal?(MISSING)

      compare(value, operator, other, nil, NO_PATTERN)
    end
    private_class_method :reads_are_matched

    # Check if a condition is matched against context
    # @param condition [Hash] Condition to evaluate
    # @param context [Hash] Context to evaluate against
    # @param get_regex [Proc] Function to get regex for pattern matching
    # @return [Boolean] True if condition matches
    def self.condition_is_matched(condition, context, get_regex)
      # A datafile's conditions have symbol keys. A hash an application builds may have text keys.
      if condition.key?(:attribute)
        attribute = condition[:attribute]
        operator = condition[:operator]
        value = condition[:value]
        regex_flags = condition[:regexFlags]
        from = condition[:valueFrom]
      else
        attribute = condition["attribute"]
        operator = condition["operator"]
        value = condition["value"]
        regex_flags = condition["regexFlags"]
        from = condition["valueFrom"]
      end
      raw_context_value = get_value_with_presence(context, attribute)
      return compare(raw_context_value, operator, value, regex_flags, get_regex) if from.nil?

      # Two attributes compared. Only an attribute is read from the context alone, and
      # nothing on the other side is read when the left side is missing.
      source = from.is_a?(Hash) ? from[:attribute] || from["attribute"] : nil
      return false unless source.is_a?(String) && !raw_context_value.equal?(MISSING)

      reads_are_matched(raw_context_value, get_value_with_presence(context, source), operator)
    end

    # A value read from the context or a variable, or MISSING, compared with a literal.
    def self.compare(raw_context_value, operator, value, regex_flags, get_regex)
      context_value_from_path = raw_context_value.equal?(MISSING) ? nil : raw_context_value
      attribute_exists = !raw_context_value.equal?(MISSING)

      case operator
      when "empty", "notEmpty"
        return false unless attribute_exists && !context_value_from_path.nil?

        size = if context_value_from_path.is_a?(String) || context_value_from_path.is_a?(Array) ||
                  context_value_from_path.is_a?(Hash)
                 context_value_from_path.size
               end
        !size.nil? && (operator == "empty" ? size.zero? : size.positive?)
      when "isNull"
        attribute_exists && context_value_from_path.nil?
      when "notNull"
        attribute_exists && !context_value_from_path.nil?
      when "equals"
        attribute_exists && strict_equal?(context_value_from_path, value)
      when "notEquals"
        !attribute_exists || !strict_equal?(context_value_from_path, value)
      when "before", "after"
        date_in_context = portable_date(context_value_from_path, true)
        date_in_condition = portable_date(value, true)
        return false unless date_in_context && date_in_condition

        if operator == "before"
          date_in_context < date_in_condition
        else
          date_in_context > date_in_condition
        end
      when "in", "notIn"
        # in / notIn (where condition value is an array)
        if attribute_exists && value.is_a?(Array) &&
           (context_value_from_path.is_a?(String) || context_value_from_path.is_a?(Numeric) || context_value_from_path.nil?)
          matched = value.any? { |candidate| strict_equal?(candidate, context_value_from_path) }
          if operator == "in"
            matched
          else # notIn
            !matched
          end
        else
          false
        end
      when "contains", "notContains", "startsWith", "endsWith", "semverEquals", "semverNotEquals", "semverGreaterThan", "semverGreaterThanOrEquals", "semverLessThan", "semverLessThanOrEquals", "matches", "notMatches"
        # string operations
        if context_value_from_path.is_a?(String) && value.is_a?(String)
          value_in_context = context_value_from_path

          case operator
          when "contains"
            value_in_context.include?(value)
          when "notContains"
            !value_in_context.include?(value)
          when "startsWith"
            value_in_context.start_with?(value)
          when "endsWith"
            value_in_context.end_with?(value)
          when "semverEquals"
            Featurevisor.compare_versions(value_in_context, value) == 0
          when "semverNotEquals"
            Featurevisor.compare_versions(value_in_context, value) != 0
          when "semverGreaterThan"
            Featurevisor.compare_versions(value_in_context, value) == 1
          when "semverGreaterThanOrEquals"
            Featurevisor.compare_versions(value_in_context, value) >= 0
          when "semverLessThan"
            Featurevisor.compare_versions(value_in_context, value) == -1
          when "semverLessThanOrEquals"
            Featurevisor.compare_versions(value_in_context, value) <= 0
          when "matches"
            regex = get_regex.call(value, regex_flags || "")
            regex.match?(value_in_context)
          when "notMatches"
            regex = get_regex.call(value, regex_flags || "")
            !regex.match?(value_in_context)
          end
        else
          false
        end
      when "greaterThan", "greaterThanOrEquals", "lessThan", "lessThanOrEquals"
        # numeric operations
        if context_value_from_path.is_a?(Numeric) && value.is_a?(Numeric)
          value_in_context = binary64(context_value_from_path)
          compared = binary64(value)

          case operator
          when "greaterThan"
            value_in_context > compared
          when "greaterThanOrEquals"
            value_in_context >= compared
          when "lessThan"
            value_in_context < compared
          when "lessThanOrEquals"
            value_in_context <= compared
          end
        else
          false
        end
      when "exists"
        attribute_exists
      when "notExists"
        !attribute_exists
      when "includesAny", "notIncludesAny"
        return false unless context_value_from_path.is_a?(Array) && value.is_a?(Array)
        return false unless value.all? { |candidate| candidate.nil? || candidate.is_a?(String) || candidate.is_a?(Integer) || candidate.is_a?(Float) || candidate == true || candidate == false }

        matched = value.any? { |candidate| context_value_from_path.any? { |actual| strict_equal?(actual, candidate) } }
        operator == "includesAny" ? matched : !matched
      when "includes", "notIncludes"
        # includes / notIncludes (where context value is an array)
        if context_value_from_path.is_a?(Array) &&
           (value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false || value.nil?)
          matched = context_value_from_path.any? { |candidate| strict_equal?(candidate, value) }
          if operator == "includes"
            matched
          else # notIncludes
            !matched
          end
        else
          false
        end
      else
        false
      end
    end

    private_class_method :compare

    # With dates, as before and after read both sides, a date alone such as
    # 2026-12-24 is midnight UTC of that day.
    def self.portable_date(value, dates = false)
      if value.is_a?(String)
        value = "#{value}T00:00:00Z" if dates && value.length == 10
        match = /\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|([+\-])([0-9]{2}):([0-9]{2}))\z/.match(value)
        return nil unless match
        return nil if value.start_with?("0000-")
        if match[2] && (match[2].to_i > 14 || match[3].to_i > 59 || (match[2] == "14" && match[3] != "00"))
          return nil
        end
        parsed = Time.iso8601(value)
        # Time.iso8601 must not normalize an invalid calendar date or clock time.
        return nil unless parsed.getlocal(match[1] ? "#{match[1]}#{match[2]}:#{match[3]}" : "+00:00").strftime("%Y-%m-%dT%H:%M:%S") == value[0, 19]
      elsif value.is_a?(Time) || value.is_a?(DateTime)
        return nil unless (1..9999).cover?(value.year)
        offset_seconds = value.is_a?(DateTime) ? value.offset * 86400 : value.utc_offset
        return nil if offset_seconds.abs > 14 * 3600
        parsed = value.to_time
      else
        return nil
      end
      milliseconds = (parsed.to_r * 1000).floor
      result = Time.at(Rational(milliseconds, 1000)).utc
      return nil if result.year < 1 || result.year > 9999
      result
    rescue ArgumentError, RangeError
      nil
    end
    private_class_method :portable_date

    # A portable timestamp, as before, after and a schema's format "date-time" read
    # it, to the millisecond, or nil: years 0001 to 9999, offsets up to 14 hours,
    # and fractions up to nine digits.
    def self.portable_timestamp(value)
      portable_date(value)
    end

    # JavaScript's whitespace and line terminators, for \s.
    PORTABLE_SPACES = '\t\n\x0B\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF'
    # Everything else, for \S inside a class.
    PORTABLE_NOT_SPACES = '\x00-\x08\x0E-\x1F\x21-\x7F\u0080-\u009F\u00A1-\u167F\u1681-\u1FFF\u200B-\u2027' \
                          '\u202A-\u202E\u2030-\u205E\u2060-\u2FFF\u3001-\uFEFE\uFF00-\u{10FFFF}'

    # A portable pattern in Onigmo's syntax, meaning what it means in JavaScript
    # with the same flags: \d and \w are ASCII, \s is JavaScript's whitespace, a
    # dot refuses only JavaScript's line terminators, and without m, ^ and $
    # match at the start and end of the value only, where Onigmo's match at every
    # line.
    def self.normalize_portable_regex(pattern, flags = '')
      multiline = flags.to_s.include?('m')
      dot_all = flags.to_s.include?('s')
      inside = {
        'd' => '0-9', 'D' => '\u{0}-\u{2F}\u{3A}-\u{10FFFF}',
        'w' => 'A-Za-z0-9_', 'W' => '\u{0}-\u{2F}\u{3A}-\u{40}\u{5B}-\u{5E}\u{60}\u{7B}-\u{10FFFF}',
        's' => PORTABLE_SPACES, 'S' => PORTABLE_NOT_SPACES
      }
      outside = {
        'd' => '[0-9]', 'D' => '[^0-9]', 'w' => '(?-i:[A-Za-z0-9_])', 'W' => '(?-i:[^A-Za-z0-9_])',
        's' => "[#{PORTABLE_SPACES}]", 'S' => "[^#{PORTABLE_SPACES}]"
      }
      output = +''
      in_class = false
      index = 0
      while index < pattern.length
        char = pattern[index]
        if char == '\\' && index + 1 < pattern.length
          code = pattern[index + 1]
          output << (in_class ? inside : outside).fetch(code, pattern[index, 2])
          index += 2
          next
        end
        if in_class
          in_class = false if char == ']'
          output << char
        elsif char == '['
          in_class = true
          output << char
        elsif char == '^' && !multiline
          output << '\A'
        elsif char == '$' && !multiline
          output << '\z'
        elsif char == '.' && !dot_all
          output << '[^\n\r\u2028\u2029]'
        else
          output << char
        end
        index += 1
      end
      output
    end
  end
end
