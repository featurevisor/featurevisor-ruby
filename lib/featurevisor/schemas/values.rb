# frozen_string_literal: true

require "json"

module Featurevisor
  module Schemas
    # Values as JSON has them, the way the JavaScript package reads them. Schema
    # nodes come from the SDK with symbol keys at every depth, and values being
    # validated have string keys.
    module Values
      ABSENT = Featurevisor::Conditions.missing_value

      module_function

      def number?(value)
        value.is_a?(Integer) || value.is_a?(Float)
      end

      def finite_number?(value)
        value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)
      end

      # A finite number with no fraction, so 2.0 is an integer, as in JavaScript.
      def integer?(value)
        value.is_a?(Integer) || (value.is_a?(Float) && value.finite? && value == value.floor)
      end

      def primitive?(value)
        value.nil? || value.is_a?(String) || value == true || value == false || finite_number?(value)
      end

      def boolean?(value)
        value == true || value == false
      end

      # Deep equality of JSON values: arrays item by item, objects key by key in any order, numbers as doubles.
      def same?(first, second)
        return first.nil? && second.nil? if first.nil? || second.nil?
        return boolean?(second) && first == second if boolean?(first)
        return number?(second) && first.to_f == second.to_f if number?(first)

        case first
        when String then second.is_a?(String) && first == second
        when Array
          second.is_a?(Array) && first.length == second.length && first.each_with_index.all? { |item, index| same?(item, second[index]) }
        when Hash
          return false unless second.is_a?(Hash) && first.length == second.length

          other = second.transform_keys(&:to_s)
          first.all? { |key, item| other.key?(key.to_s) && same?(item, other[key.to_s]) }
        else false
        end
      end

      # The kind of a value, as an issue names what it received.
      def kind_of(value)
        case value
        when nil then "null"
        when true, false then "boolean"
        when Array then "array"
        when Hash then "object"
        when String then "string"
        when Integer then "number"
        when Float
          return "number" if value.finite?

          value.nan? ? "NaN" : (value.positive? ? "Infinity" : "-Infinity")
        else value.class.name.to_s.split("::").last.downcase
        end
      end

      # A value as JSON decodes it, with string keys at every depth. Symbols are
      # strings, and a Struct or anything with to_h becomes a Hash.
      def plain(value, depth = 0)
        return value if depth > 256

        case value
        when nil, String, Integer, Float, true, false then value
        when Symbol then value.to_s
        when Hash then value.each_with_object({}) { |(key, item), result| result[key.to_s] = plain(item, depth + 1) }
        when Array then value.map { |item| plain(item, depth + 1) }
        when Struct then plain(value.to_h, depth + 1)
        else
          value.respond_to?(:to_h) && !value.is_a?(Numeric) ? plain(value.to_h, depth + 1) : value
        end
      end

      # A number as JavaScript writes it: 2 for 2.0, 0.0001, 1e+21. The digits are the shortest that read
      # back as the same double, which Float#to_s gives, placed as JavaScript places them.
      def number_text(value)
        return value.to_s if value.is_a?(Integer)
        return "NaN" if value.nan?
        return (value.positive? ? "Infinity" : "-Infinity") if value.infinite?
        return "0" if value.zero?

        match = /\A(-?)(\d+)(?:\.(\d+))?(?:e([+-]?\d+))?\z/.match(value.to_s)
        return value.to_s unless match

        sign = match[1]
        digits = "#{match[2]}#{match[3]}"
        # Where the decimal point sits among the digits, once leading zeros are gone.
        point = match[2].length + match[4].to_i
        trimmed = digits.sub(/\A0+/, "")
        point -= digits.length - trimmed.length
        digits = trimmed.sub(/0+\z/, "")
        count = digits.length
        return "#{sign}#{digits}#{"0" * (point - count)}" if count <= point && point <= 21
        return "#{sign}#{digits[0, point]}.#{digits[point..]}" if point.positive? && point <= 21
        return "#{sign}0.#{"0" * -point}#{digits}" if point > -6 && point <= 0

        exponent = point - 1
        mantissa = count == 1 ? digits : "#{digits[0]}.#{digits[1..]}"
        "#{sign}#{mantissa}e#{exponent.negative? ? "-" : "+"}#{exponent.abs}"
      end

      # JSON text as JavaScript's JSON.stringify writes it, for messages.
      def stringify(value)
        case value
        when nil then "null"
        when true, false then value.to_s
        when Integer then value.to_s
        when Float then value.finite? ? number_text(value) : "null"
        when String then JSON.generate(value)
        when Symbol then JSON.generate(value.to_s)
        when Array then "[#{value.map { |item| stringify(item) }.join(",")}]"
        when Hash then "{#{value.map { |key, item| "#{JSON.generate(key.to_s)}:#{stringify(item)}" }.join(",")}}"
        else JSON.generate(value.to_s)
        end
      end

      # A key of a schema node, which the SDK decodes as a symbol.
      def child(node, key)
        node.is_a?(Hash) ? node[key.to_sym] : nil
      end
    end
  end
end
