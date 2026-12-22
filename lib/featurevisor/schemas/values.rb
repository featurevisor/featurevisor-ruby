# frozen_string_literal: true

# Fiber.current is not built in before Ruby 3.1.
require "fiber"

require "json"

module Featurevisor
  module Schemas
    # Values as JSON has them, the way the JavaScript package reads them. Schema
    # nodes come from the SDK with symbol keys at every depth, and values being
    # validated have string keys.
    module Values
      ABSENT = Featurevisor::Conditions.missing_value

      # How deep two values are compared and read as text. Past it they are the same.
      MAX_TEXT_DEPTH = 1024
      # How deep objects, lists and paths go before a fiber walks them on a thread.
      ON_STACK_DEPTH = 32

      module_function

      def number?(value)
        value.is_a?(Integer) || value.is_a?(Float)
      end

      # A number a double can hold, since every number is read as one: an integer beyond a double is not finite.
      def finite_number?(value)
        (value.is_a?(Integer) || value.is_a?(Float)) && value.to_f.finite?
      end

      # A finite number with no fraction, so 2.0 is an integer, as in JavaScript.
      def integer?(value)
        value.is_a?(Integer) ? value.to_f.finite? : (value.is_a?(Float) && value.finite? && value == value.floor)
      end

      def primitive?(value)
        value.nil? || value.is_a?(String) || value == true || value == false || finite_number?(value)
      end

      def boolean?(value)
        value == true || value == false
      end

      # Deep equality of JSON values: arrays item by item, objects key by key in any order, numbers as doubles.
      # Deeper than any schema reads two values are the same, so a hostile one cannot run the stack out.
      def same?(first, second, depth = 0)
        return true if depth > MAX_TEXT_DEPTH
        return first.nil? && second.nil? if first.nil? || second.nil?
        return boolean?(second) && first == second if boolean?(first)
        return number?(second) && first.to_f == second.to_f if number?(first)

        case first
        when String then second.is_a?(String) && first == second
        # Loops rather than blocks, which take several times the stack a level.
        when Array
          return false unless second.is_a?(Array) && first.length == second.length

          index = 0
          index += 1 while index < first.length && same?(first[index], second[index], depth + 1)
          index == first.length
        when Hash
          return false unless second.is_a?(Hash) && first.length == second.length

          other = second.transform_keys(&:to_s)
          keys = first.keys
          index = 0
          index += 1 while index < keys.length && other.key?(keys[index].to_s) && same?(first[keys[index]], other[keys[index].to_s], depth + 1)
          index == keys.length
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
        when Integer, Float
          number = value.to_f
          return "number" if number.finite?

          number.nan? ? "NaN" : (number.positive? ? "Infinity" : "-Infinity")
        else value.class.name.to_s.split("::").last.downcase
        end
      end

      # Whether a value given is the very one held: the same object, or text or a number that cannot be told from
      # it, as -0.0 can from 0.0 and 1 from 1.0.
      def held?(given, held)
        return true if given.equal?(held)

        case given
        when String then held.instance_of?(String) && given == held
        when Integer then held.is_a?(Integer) && given == held
        when Float
          held.is_a?(Float) && (given.nan? ? held.nan? : given == held && (!given.zero? || (1 / given) == (1 / held)))
        else false
        end
      end

      # Whether a value nests deeper than is walked on the stack at hand.
      def deep?(value, depth = 0)
        case value
        when Hash
          return true if depth > ON_STACK_DEPTH

          value.each_value { |item| return true if deep?(item, depth + 1) }
        when Array, Struct
          return true if depth > ON_STACK_DEPTH

          value.each { |item| return true if deep?(item, depth + 1) }
        end
        false
      end

      # Whether what is about to be walked calls for a thread: a fiber's stack is a fraction of a thread's, so a deep
      # value or a long path would run it out. A thread's own fiber has its whole stack, and a thread of its own would
      # lose what the application keeps per thread. A fiber made with blocking: true counts as one too, so validating
      # in it fails closed with stack_too_deep.
      def needs_stack?(value, steps, view, long = false)
        (long || steps.length > ON_STACK_DEPTH || view&.deep? || deep?(value)) && !Fiber.current.blocking?
      end

      # Runs the block on a new thread, under what the caller keeps per fiber and per thread, which a module may
      # read a request's user from.
      def on_full_stack
        caller = Thread.current
        locals = caller.keys.map { |key| [key, caller[key]] }
        variables = caller.thread_variables.map { |key| [key, caller.thread_variable_get(key)] }
        # Rails keeps its current attributes here, by thread or by fiber as the application says.
        state = defined?(ActiveSupport::IsolatedExecutionState) && ActiveSupport::IsolatedExecutionState
        owner = state && (state.isolation_level == :fiber ? Fiber.current : Thread.current)
        Thread.new do
          Thread.current.report_on_exception = false
          locals.each { |key, value| Thread.current[key] = value }
          variables.each { |key, value| Thread.current.thread_variable_set(key, value) }
          next yield unless state

          # Rails 8.1 shares the state while a block runs, and earlier releases for good, ignoring the block.
          answer = nil
          state.share_with(owner) { answer = [yield] }
          (answer || [yield]).first
        end.value
      end

      # A value as JSON decodes it, with string keys at every depth. Symbols are
      # strings, and a Struct or anything with to_h becomes a Hash.
      def plain(value, depth = 0)
        return value if depth > 256

        case value
        # Text that is UTF-8 and valid, the usual case, needs no conversion.
        when String then value.encoding == Encoding::UTF_8 && value.valid_encoding? ? value : text(value)
        when nil, Integer, Float, true, false then value
        when Symbol then value.to_s
        when Hash
          # Only a symbol can read as the text of another key, so only keys that mix them are compared.
          symbols = false
          value.each_with_object({}) do |(key, item), result|
            symbols ||= key.is_a?(Symbol)
            name = key.is_a?(String) && key.encoding == Encoding::UTF_8 && key.valid_encoding? ? key : text(key.to_s)
            raise ArgumentError, "Two keys of the value are the same text, #{name.inspect}" if symbols && result.key?(name)

            result[name] = plain(item, depth + 1)
          end
        when Array then value.map { |item| plain(item, depth + 1) }
        when Struct then plain(value.to_h, depth + 1)
        else
          value.respond_to?(:to_h) && !value.is_a?(Numeric) ? plain(value.to_h, depth + 1) : value
        end
      end

      UTF8 = Encoding::UTF_8
      private_constant :UTF8

      # Whether a value is plain already: hashes with text keys, arrays, valid UTF-8 text and numbers, nothing nested
      # deeper than is walked where it is. Such a value is read as it is, and needs no copy.
      def plain?(value, depth = 0)
        case value
        when Hash
          return false if depth > ON_STACK_DEPTH || !value.instance_of?(Hash) || value.compare_by_identity?

          value.each do |key, item|
            return false unless key.instance_of?(String) && (key.ascii_only? || (key.encoding.equal?(UTF8) && key.valid_encoding?))

            case item
            when String then return false unless item.ascii_only? || (item.encoding.equal?(UTF8) && item.valid_encoding?)
            when Integer, Float, nil, true, false then next
            else return false unless plain?(item, depth + 1)
            end
          end
          true
        when Array
          return false if depth > ON_STACK_DEPTH || !value.instance_of?(Array)

          value.each do |item|
            case item
            when String then return false unless item.ascii_only? || (item.encoding.equal?(UTF8) && item.valid_encoding?)
            when Integer, Float, nil, true, false then next
            else return false unless plain?(item, depth + 1)
            end
          end
          true
        when String then value.encoding.equal?(UTF8) && value.valid_encoding?
        when nil, Integer, Float, true, false then true
        else false
        end
      end

      # The value as validating reads it: the value itself when it is plain, and else its plain copy.
      def read_as_given(value)
        plain?(value) ? value : plain(value)
      end

      # A number as JavaScript writes it: 2 for 2.0, 0.0001, 1e+21. The digits are the shortest that read
      # back as the same double, which Float#to_s gives, placed as JavaScript places them.
      def number_text(value)
        value = value.to_f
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
        when Integer, Float then value.to_f.finite? ? number_text(value) : "null"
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

      # The key's value in a value being validated, whose keys are text, or ABSENT for anything else.
      def child_of(value, key)
        value.is_a?(Hash) && value.key?(key) ? value[key] : ABSENT
      end

      # The white space JavaScript's \s matches, which no language's own trim agrees on: U+0085 is not
      # in it, and U+00A0, U+1680 and U+FEFF are.
      SPACE = "\t\n\v\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF"
      LEADING_SPACE = /\A[#{SPACE}]+/
      TRAILING_SPACE = /[#{SPACE}]+\z/
      ONLY_SPACE = /\A[#{SPACE}]*\z/
      private_constant :LEADING_SPACE, :TRAILING_SPACE, :ONLY_SPACE

      # What stands for an invalid byte, a character no text holds, so a value with one fails every pattern.
      INVALID = "\uFFFF"

      # Text as UTF-8 that never raises: another encoding is converted, and each invalid byte is one character,
      # which no pattern matches and no key of a schema is.
      def text(string)
        return string if string.encoding == Encoding::UTF_8 && string.valid_encoding?

        converted = begin
          [Encoding::UTF_8, Encoding::BINARY, Encoding::US_ASCII].include?(string.encoding) ? nil : string.encode(Encoding::UTF_8)
        rescue EncodingError
          nil
        end
        converted ||= string.dup.force_encoding(Encoding::UTF_8)
        converted.valid_encoding? ? converted : converted.scrub { |bytes| INVALID * bytes.bytesize }
      end

      # The text without the white space around it.
      def trim(text)
        text.sub(LEADING_SPACE, "").sub(TRAILING_SPACE, "")
      end

      # Whether text is empty or all white space.
      def blank_text?(text)
        ONLY_SPACE.match?(text)
      end

      # A value as text that two values share when same? calls them the same, so a repeat in a long list is found in one pass.
      def text_of(value, depth = 0)
        return "\u2026" if depth > MAX_TEXT_DEPTH

        case value
        # Loops rather than blocks, so a thread's stack holds every level read.
        when Array
          texts = []
          texts << text_of(value[texts.length], depth + 1) while texts.length < value.length
          "[#{texts.join(",")}]"
        when Hash
          entries = value.map { |key, item| [key.to_s, item] }.sort_by(&:first)
          texts = []
          while texts.length < entries.length
            key, item = entries[texts.length]
            texts << "#{JSON.generate(key)}:#{text_of(item, depth + 1)}"
          end
          "{#{texts.join(",")}}"
        when String then JSON.generate(value)
        when Float, Integer then number_text(value)
        when nil then "null"
        else value.to_s
        end
      end

      # Whether two values are the same for the engine, for what compares one a schema holds with one given:
      # a value that is only its own object, such as the ABSENT marker, equals itself.
      def same_read?(first, second)
        return first == second if first.is_a?(String) && second.is_a?(String)
        return first.equal?(second) if first.is_a?(Hash) || first.is_a?(Array) || second.is_a?(Hash) || second.is_a?(Array)

        first.eql?(second) || (first.is_a?(Float) && second.is_a?(Float) && first.nan? && second.nan?)
      end

      # Where a value holds more than JSON values, such as a date, a function or NaN, as a path from it, or nil where it
      # holds JSON values only.
      def not_json(value, at = "", depth = 0)
        return at.empty? ? "the params" : at if depth > 64

        case value
        when nil, true, false, String then nil
        when Integer then nil
        when Float then value.finite? ? nil : (at.empty? ? "the params" : at)
        when Array
          value.each_with_index do |item, index|
            found = not_json(item, "#{at}[#{index}]", depth + 1)
            return found if found
          end
          nil
        when Hash
          value.each do |key, item|
            found = not_json(item, at.empty? ? key.to_s : "#{at}.#{key}", depth + 1)
            return found if found
          end
          nil
        else at.empty? ? "the params" : at
        end
      end

      # A copy frozen through, that shares nothing with what it copies, for an issue's params to hold the schema's own
      # choices and constant without a change to them reaching the rules.
      def frozen_copy(value)
        case value
        when Hash then value.each_with_object({}) { |(key, item), result| result[key] = frozen_copy(item) }.freeze
        when Array then value.map { |item| frozen_copy(item) }.freeze
        when String then -value
        else value
        end
      end

      # A copy that shares nothing with the datafile, for a form to change, with text keys.
      def copy(value)
        case value
        when Hash then value.each_with_object({}) { |(key, item), result| result[key.to_s] = copy(item) }
        when Array then value.map { |item| copy(item) }
        when Symbol then value.to_s
        else value
        end
      end
    end
  end
end
