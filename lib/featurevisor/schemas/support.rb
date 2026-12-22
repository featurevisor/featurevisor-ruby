# frozen_string_literal: true

require "json"

module Featurevisor
  module Schemas
    # Field paths as form libraries write them: address.city, items.0.name, items[].name, labels.*.
    module Paths
      Step = Struct.new(:kind, :key, :index) do
        def part
          case kind
          when :key then key
          when :index then index.to_s
          when :items then "[]"
          else "*"
          end
        end
      end

      # The steps a path or a form name can take into a value, far deeper than any form.
      MAX_STEPS = 256

      # Concrete paths, for asking whether any is at or inside a place without comparing each with each.
      class Tree
        def initialize
          @root = {}
          @any = false
        end

        def add(path)
          @any = true
          path.reduce(@root) { |part, step| part[step.to_s] ||= {} }
        end

        # Whether a path added is path, or one inside it.
        def reaches?(path)
          part = @root
          path.each do |step|
            part = part[step.to_s]
            return false unless part
          end
          @any
        end
      end

      INDEX = /\A(?:0|[1-9][0-9]{0,8})\z/
      ITEMS = Step.new(:items, nil, nil).freeze
      VALUES = Step.new(:values, nil, nil).freeze

      module_function

      # A step's text is *, an index or a key, read before a bracket's quotes go, so ["0"] is the key 0.
      def step(text, name = text)
        return VALUES if text == "*"
        return Step.new(:index, nil, text.to_i) if INDEX.match?(text)

        # Frozen, since an issue's path can hold it.
        Step.new(:key, -name, nil)
      end

      # Whether parse reads a key as that one key, so 2fa does and 2, * and a.b do not.
      def reads_as_key?(key)
        !key.empty? && key != "*" && !INDEX.match?(key) && !key.match?(/[.\[\]]/)
      end

      # The text of a key quoted in brackets, from the quote at start, and where the bracket after it closes, or nil
      # where no bracket follows the closing quote. A backslash escapes the next character, and double quotes read
      # as JSON reads them.
      def read_quoted(chars, start)
        quote = chars[start]
        index = start + 1
        while index < chars.length
          char = chars[index]
          if char == "\\"
            index += 2
            next
          end
          if char == quote
            return nil unless chars[index + 1] == "]"

            inside = chars[(start + 1)...index].join
            key = inside.gsub(/\\(.)/m) { Regexp.last_match(1) }
            if quote == '"'
              key = begin
                JSON.parse("\"#{inside}\"")
              rescue JSON::ParserError
                # An escape JSON does not know stands for the character after it.
                key
              end
            end
            return [key, index + 1]
          end
          index += 1
        end
        nil
      end

      # A number after a dot or in brackets is an index, so items.0 and items[0] are the same. A key in quotes in
      # brackets is that key, whatever it holds, so labels["member.joined"] and labels["2024"] are keys, as
      # format_steps writes them. Read once, in time that grows with the length of the path whatever its
      # characters, and with a limit, it stops as soon as it has more steps than the limit, so a long name from a
      # request is refused early.
      def parse(path, limit = nil)
        # A request's name can hold bytes that are no UTF-8, which no issue's path may.
        chars = Values.text(path.to_s).chars
        steps = []
        key = +""
        index = 0
        length = chars.length
        closes = true
        while index < length
          character = chars[index]
          if character == "."
            steps << step(key) unless key.empty?
            key = +""
            index += 1
          elsif character == "["
            steps << step(key) unless key.empty?
            key = +""
            quoted = chars[index + 1] == '"' || chars[index + 1] == "'" ? read_quoted(chars, index + 1) : nil
            if quoted
              steps << Step.new(:key, -quoted[0], nil)
              index = quoted[1] + 1
              return steps if limit && steps.length > limit

              next
            end
            finish = nil
            if closes
              scan = index + 1
              scan += 1 while scan < length && chars[scan] != "]"
              scan < length ? finish = scan : closes = false
            end
            inside = chars[(index + 1)...(finish || length)].join
            # One quote goes at each end, of either kind, as JavaScript's /^["']|["']$/g takes them.
            steps << (inside.empty? ? ITEMS : step(inside, inside.sub(/\A["']/, "").sub(/["']\z/, "")))
            index = finish ? finish + 1 : length
          else
            key << character
            index += 1
          end
          return steps if limit && steps.length > limit
        end
        steps << step(key) unless key.empty?
        steps
      end

      PARSED_LIMIT = 1024
      @parsed = {}
      private_constant :PARSED_LIMIT

      # parse for names a request repeats, such as the names of a form: kept up to a bound, and never changed.
      # Read without a lock, as a hit is one lookup, and what a thread stores is whole before it is stored.
      def parse_known(path, limit = nil)
        found = @parsed[path]
        return found if found

        steps = parse(path, limit).freeze
        # A long name is read and not kept, since what is kept is bounded by count and not by size.
        return steps if path.to_s.length > 256

        @parsed = {} if @parsed.size >= PARSED_LIMIT
        @parsed[-path.to_s] = steps
      end

      # A key in brackets, quoted as JSON quotes text, for a key parse would read otherwise: one with a dot, a
      # bracket or nothing in it, *, or digits that read as an index.
      def quoted_key(key)
        "[#{JSON.generate(key)}]"
      end

      # A path with a key after it: by a dot, or quoted in brackets where a path would read the key otherwise.
      def join_key(at, key)
        key = key.to_s
        return at + quoted_key(key) unless reads_as_key?(key)

        at.empty? ? key : "#{at}.#{key}"
      end

      # A path as a handle writes it, the one writer of paths: keys by dots, each quoted in brackets where a path
      # would read it otherwise, such as labels["member.joined"], indexes by dots, [] for every item and * for
      # every value.
      def format_steps(steps)
        text = +""
        steps.each do |step|
          case step.kind
          when :key then text = join_key(text, step.key)
          when :index then text = text.empty? ? step.index.to_s : "#{text}.#{step.index}"
          when :items then text += "[]"
          else text = text.empty? ? "*" : "#{text}.*"
          end
        end
        text
      end

      # A path of keys and indexes as a field name with dots, such as items.0.name, the names forms give their
      # inputs: indexes by dots, and keys as format_steps writes them, quoted where a path would read them otherwise.
      def format_path(path)
        return path[0].to_s if path.length == 1 && path[0].is_a?(String) && reads_as_key?(path[0])

        text = +""
        path.each do |part|
          text = part.is_a?(Integer) ? (text.empty? ? part.to_s : "#{text}.#{part}") : join_key(text, part)
        end
        text
      end

      # A field's message path: keys, [] for items and * for an open object's values.
      def message_path(field)
        parse(field).map { |step| step.kind == :key ? step.key : (step.kind == :values ? "*" : "[]") }
      end

      def at_or_inside?(inner, outer)
        inner.length >= outer.length && outer.each_with_index.all? { |part, index| inner[index].to_s == part.to_s }
      end

      def matches_steps?(path, steps)
        return false if path.length < steps.length

        steps.each_with_index.all? do |step, index|
          case step.kind
          when :index then path[index].to_s == step.index.to_s
          when :key then path[index].to_s == step.key
          else true
          end
        end
      end

      # Whether steps start with the given ones, each the same: the same key, the same index, or [] with [].
      def starts_with?(steps, start)
        return false if steps.length < start.length

        start.each_with_index.all? do |step, at|
          other = steps[at]
          step.kind == other.kind && step.key == other.key && step.index == other.index
        end
      end

      def steps_of(path)
        path.map { |part| part.is_a?(Integer) ? Step.new(:index, nil, part) : Step.new(:key, part.to_s, nil) }
      end
    end

    # How issues are worded: the form's messages, then the schema's, then the application's, then the default.
    module Messages
      Scope = Struct.new(:messages, :base)
      Lookup = Struct.new(:mpath, :scopes, :title, :own, :list_title, :value_key)
      Sources = Struct.new(:form, :app, :info)
      SEPARATOR = "\u001f"
      PLACEHOLDER = /\{\{|\}\}|\{([^{}]*)\}/
      LIST_PLACEHOLDER = /\{(?:options|titles)\}/
      TYPE_NAMES = {
        "string" => "a string", "integer" => "an integer", "number" => "a number", "boolean" => "a boolean",
        "object" => "an object", "array" => "an array", "primitive" => "a string, number, boolean or null"
      }.freeze

      module_function

      # A form's messages by field, as a schema's messages are written: a key that holds a message is an issue
      # code, and a key that holds a map is a field path, read as field reads one. So "address.city" written out
      # and address with city inside it word the same field, and an item is [] at any index.
      def form_messages(messages)
        by_path = {}
        add = lambda do |prefix, map|
          map.each do |name, entry|
            if entry.is_a?(Hash)
              add.call(prefix + Paths.message_path(name.to_s), entry)
            else
              (by_path[prefix.join(SEPARATOR)] ||= {})[name.to_s] = entry
            end
          end
        end
        add.call([], messages || {})
        by_path
      end

      def navigate(messages, steps, from)
        node = messages
        steps[from..].each do |step|
          return nil unless node.is_a?(Hash)

          node = Values.child(node, step)
        end
        node.is_a?(Hash) ? node : nil
      end

      def format_param(value)
        case value
        when Array then value.map { |item| format_param(item) }.join(", ")
        when String then value
        when nil then "null"
        when true, false then value.to_s
        when Integer, Float then Values.number_text(value)
        else Values.stringify(value)
        end
      end

      # Fills {name} from params. Lists are joined with commas, and {{ and }} write braces.
      def fill(template, params)
        template.gsub(PLACEHOLDER) do |match|
          next "{" if match == "{{"
          next "}" if match == "}}"

          name = Regexp.last_match(1).to_sym
          # A name the params lack fills nothing, as undefined does in JavaScript.
          params.key?(name) ? format_param(params[name]) : ""
        end
      end

      # What a message says, or nil for a function that answers no text, which the next message then words.
      def apply(message, params, info)
        return fill(message.to_s, params) unless message.respond_to?(:call)

        said = message.call(params, info)
        said.is_a?(String) ? said : nil
      end

      def param(params, name)
        params.key?(name) ? format_param(params[name]) : "undefined"
      end

      def subject(path)
        path.empty? ? "Value" : "Value at #{JSON.generate(Paths.format_path(path))}"
      end

      FORMATS = {
        "date" => "a date such as 2026-01-31", "date-time" => "a timestamp such as 2026-01-31T09:00:00Z",
        "semver" => "a version such as 1.2.3"
      }.freeze
      # What a value of each type is to someone filling in a form.
      KINDS = { "string" => "text", "integer" => "a whole number", "number" => "a number", "boolean" => "yes or no" }.freeze

      def characters(count)
        count == 1 ? "character" : "characters"
      end

      def items(count)
        count == 1 ? "item" : "items"
      end

      # The choices an enum names, or nil for none, as for an option source or a list read from a table with
      # no entry: their titles when every one has one, since those are what a person picks from.
      def choices(params)
        listed = params.key?(:titles) ? params[:titles] : params[:options]
        return nil unless listed.is_a?(Array) && !listed.empty?

        listed.map { |option| option.is_a?(String) ? option : Values.stringify(option) }.join(", ")
      end

      # The default wording for a field that has a title: what is wrong, in the words of the form it is in.
      # What was found stays in the issue's params, since whoever typed it can see it.
      def titled_message(title, code, params)
        case code
        when "type"
          kind = KINDS[params[:type].to_s]
          kind ? "#{title} must be #{kind}." : "#{title} is not valid."
        when "const"
          # A box that has to be ticked.
          params[:const] == true ? "#{title} is required." : "#{title} must be #{format_param(params[:const])}."
        when "enum" then choices(params) ? "#{title} must be one of #{choices(params)}." : "#{title} is not one of its choices."
        when "minimum" then "#{title} must be at least #{param(params, :minimum)}."
        when "maximum" then "#{title} must be at most #{param(params, :maximum)}."
        when "exclusiveMinimum" then "#{title} must be more than #{param(params, :exclusiveMinimum)}."
        when "exclusiveMaximum" then "#{title} must be less than #{param(params, :exclusiveMaximum)}."
        when "multipleOf" then "#{title} must be a multiple of #{param(params, :multipleOf)}."
        when "minLength" then "#{title} must be at least #{param(params, :minLength)} #{characters(params[:minLength])} long."
        when "maxLength" then "#{title} must be at most #{param(params, :maxLength)} #{characters(params[:maxLength])} long."
        when "pattern" then "#{title} is not in the expected format."
        when "format" then "#{title} must be #{FORMATS[params[:format].to_s]}."
        when "minItems" then "#{title} must have at least #{param(params, :minItems)} #{items(params[:minItems])}."
        when "maxItems" then "#{title} must have at most #{param(params, :maxItems)} #{items(params[:maxItems])}."
        when "uniqueItems" then "#{title} must not have the same item twice."
        when "required" then "#{title} is required."
        when "oneOf", "refine" then "#{title} is not valid."
        when "refineError" then "#{title} could not be checked."
        end
      end

      # The default wording of each issue: a titled field's own, or else lint's English, which names the path
      # and what was found for whoever wrote the code.
      def default_message(code, params, path, mpath)
        # A schema's own title names the whole form, not a field in it.
        title = params[:title]
        titled = !mpath.empty? && title.is_a?(String) ? titled_message(title, code, params) : nil
        return titled if titled

        at = subject(path)
        case code
        when "type" then "#{at} must be #{TYPE_NAMES[params[:type].to_s] || format_param(params[:type])} (got #{param(params, :received)})."
        when "const" then "#{at} must equal #{Values.stringify(params[:const])}."
        when "enum" then choices(params) ? "#{at} must be one of #{choices(params)}." : "#{at} is not one of its choices."
        when "minimum" then "#{at} must be at least #{param(params, :minimum)} (got #{param(params, :value)})."
        when "maximum" then "#{at} must be at most #{param(params, :maximum)} (got #{param(params, :value)})."
        when "exclusiveMinimum" then "#{at} must be more than #{param(params, :exclusiveMinimum)} (got #{param(params, :value)})."
        when "exclusiveMaximum" then "#{at} must be less than #{param(params, :exclusiveMaximum)} (got #{param(params, :value)})."
        when "multipleOf" then "#{at} must be a multiple of #{param(params, :multipleOf)} (got #{param(params, :value)})."
        when "minLength" then "#{at} must be at least #{param(params, :minLength)} #{characters(params[:minLength])} long (got #{param(params, :length)})."
        when "maxLength" then "#{at} must be at most #{param(params, :maxLength)} #{characters(params[:maxLength])} long (got #{param(params, :length)})."
        when "pattern" then "#{at} does not match the expected pattern."
        when "format" then "#{at} must be #{FORMATS[params[:format].to_s]}."
        when "minItems" then "#{at} must have at least #{param(params, :minItems)} #{items(params[:minItems])} (got #{param(params, :count)})."
        when "maxItems" then "#{at} must have at most #{param(params, :maxItems)} #{items(params[:maxItems])} (got #{param(params, :count)})."
        when "uniqueItems" then "#{at} must not repeat items (item #{param(params, :index)} repeats an earlier one)."
        when "required" then "#{at} is required."
        when "additionalProperties" then "#{at} is not allowed."
        when "oneOf"
          params[:matches] == 0 ? "#{at} does not match any of the allowed shapes." : "#{at} must match exactly one of the allowed shapes (matched #{param(params, :matches)})."
        when "refine" then "#{at} is not valid."
        when "refineError" then "#{at} could not be checked."
        when "schemaNotFound"
          if params.key?(:field)
            "Field #{Values.stringify(params[:field])} was not found in schema #{Values.stringify(params[:schema])}."
          else
            "Schema #{Values.stringify(params[:schema])} was not found."
          end
        else "#{at} is not valid."
        end
      end

      # Only text or a function words an issue, so any other value from the application or a form is passed over.
      def wording?(message)
        message.is_a?(String) || message.is_a?(Symbol) || message.respond_to?(:call)
      end

      def fits?(message, listless)
        !listless || !message.is_a?(String) || !LIST_PLACEHOLDER.match?(message)
      end

      # The message an issue carries, the first of: a check's own message, the
      # form's for the field, the schema's from the outside in, an issue entry's
      # own, the application's for the code, and the default. A message is for the
      # field it names, never for fields inside it.
      def choose(code, params, path, lookup, sources, own_message = nil)
        return fill(own_message, params) unless own_message.nil?

        # An option source's enum names no list, so a wording that fills one in is passed over.
        listless = code == "enum" && !params.key?(:options) && !params.key?(:titles)
        form = sources.form.dig(lookup.mpath.join(SEPARATOR), code)
        if wording?(form) && fits?(form, listless)
          said = apply(form, params, sources.info)
          return said unless said.nil?
        end

        lookup.scopes.each do |scope|
          next if scope.base > lookup.mpath.length

          template = navigate(scope.messages, lookup.mpath, scope.base)&.dig(code.to_sym)
          return fill(template, params) if template.is_a?(String) && fits?(template, listless)
        end
        return fill(lookup.own, params) if lookup.own.is_a?(String) && fits?(lookup.own, listless)

        app = sources.app[code]
        if wording?(app) && fits?(app, listless)
          said = apply(app, params, sources.info)
          return said unless said.nil?
        end

        default_message(code, params, path, lookup.mpath)
      end
    end

    # Schema patterns, written for JavaScript's RegExp with the u flag, compiled to
    # mean the same in Ruby's Onigmo. Both read code points, so ^.$ takes an emoji
    # in each. Without the rewrites, Onigmo's ^ and $ match at every line, its .
    # takes \r, its \s misses NBSP and the BOM, \h is a hex digit, and && inside a
    # class intersects. What the u flag rejects, such as an escaped letter without
    # a meaning or a lone brace, does not compile here either, so it fails every
    # value as it does in JavaScript.
    module Patterns
      SPACES = "\\t\\n\\x0B\\f\\r \\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000\\uFEFF"
      NOT_SPACES = "\\x00-\\x08\\x0E-\\x1F\\x21-\\x7F\\u0080-\\u009F\\u00A1-\\u167F\\u1681-\\u1FFF\\u200B-\\u2027\\u202A-\\u202E" \
                   "\\u2030-\\u205E\\u2060-\\u2FFF\\u3001-\\uFEFE\\uFF00-\\u{10FFFF}"
      NOT_DIGITS = "\\x00-\\x2F\\x3A-\\x7F\\u0080-\\u{10FFFF}"
      NOT_WORD = "\\x00-\\x2F\\x3A-\\x40\\x5B-\\x5E\\x60\\x7B-\\x7F\\u0080-\\u{10FFFF}"
      FAILED = Object.new.freeze
      @cache = {}
      @mutex = Mutex.new

      module_function

      # The pattern compiled, or nil when Ruby cannot compile it.
      def compile(source)
        cached = @mutex.synchronize { @cache[source] }
        if cached.nil?
          cached = begin
            translated = translate(source)
            translated ? Regexp.new(translated) : FAILED
          rescue RegexpError, ArgumentError
            FAILED
          end
          @mutex.synchronize { @cache[source] = cached if @cache.size < 4096 }
        end
        cached.equal?(FAILED) ? nil : cached
      end

      def quantifier_end(source, start)
        index = start + 1
        index += 1 while index < source.length && source[index].match?(/[0-9]/)
        return nil if index == start + 1 || index >= source.length
        return index if source[index] == "}"
        return nil unless source[index] == ","

        index += 1
        index += 1 while index < source.length && source[index].match?(/[0-9]/)
        index < source.length && source[index] == "}" ? index : nil
      end

      # Characters the u flag lets an escape name as themselves, besides - in a class.
      SYNTAX = "^$\\.*+?()[]{}|/"

      # JavaScript's pattern in Onigmo's syntax, or nil for one the u flag rejects.
      def translate(source)
        out = +""
        in_class = false
        # The class's last item, which a dash can make the low end of a range, and whether one waits for its high end.
        last_atom = nil
        range_pending = false
        # Notes an item of a class, refusing a range bounded by a class such as \d, as u does.
        class_item = lambda do |atom|
          next true unless in_class

          if range_pending
            next false if atom == :class_escape || last_atom == :class_escape

            last_atom = nil
            range_pending = false
          else
            last_atom = atom
          end
          true
        end
        index = 0
        while index < source.length
          current = source[index]
          if current == "\\"
            return nil if index + 1 >= source.length

            code = source[index + 1]
            index += 2
            return nil unless class_item.call("dDwWsS".include?(code) ? :class_escape : :character)

            out << case code
                   when "d" then in_class ? "0-9" : "[0-9]"
                   when "D" then in_class ? NOT_DIGITS : "[^0-9]"
                   when "w" then in_class ? "A-Za-z0-9_" : "[A-Za-z0-9_]"
                   when "W" then in_class ? NOT_WORD : "[^A-Za-z0-9_]"
                   when "s" then in_class ? SPACES : "[#{SPACES}]"
                   when "S" then in_class ? NOT_SPACES : "[^#{SPACES}]"
                   when "v" then "\\x0B"
                   when "b" then in_class ? "\\x08" : "\\b"
                   when "B"
                     return nil if in_class

                     "\\B"
                   when "n", "r", "t", "f" then "\\#{code}"
                   when "u"
                     hexadecimal = source[index, 4]
                     if hexadecimal&.match?(/\A\h{4}\z/)
                       index += 4
                       "\\u#{hexadecimal}"
                     elsif source[index] == "{" && (finish = source.index("}", index)) &&
                           source[(index + 1)...finish].match?(/\A\h+\z/) &&
                           source[(index + 1)...finish].hex <= 0x10FFFF
                       digits = source[(index + 1)...finish]
                       index = finish + 1
                       "\\u{#{digits}}"
                     else
                       return nil
                     end
                   when "x"
                     hexadecimal = source[index, 2]
                     return nil unless hexadecimal&.match?(/\A\h{2}\z/)

                     index += 2
                     "\\x#{hexadecimal}"
                   when "c"
                     letter = source[index]
                     return nil unless letter&.match?(/\A[A-Za-z]\z/)

                     index += 1
                     format("\\x%02X", letter.ord % 32)
                   when "0"
                     return nil if source[index]&.match?(/[0-9]/)

                     "\\x00"
                   when /\A[1-9]\z/
                     # A back reference, which lint refuses in delivered schemas.
                     "\\#{code}"
                   else
                     # The u flag rejects an escape without a meaning, such as \a or \- outside a class.
                     return nil unless SYNTAX.include?(code) || (in_class && code == "-")

                     Regexp.escape(code).then { |escaped| escaped == code ? "\\#{code}" : escaped }
                   end
            next
          end
          if in_class
            if current == "]"
              in_class = false
              out << "]"
              index += 1
              next
            end
            ranges = false
            if current == "-" && last_atom && !range_pending && index + 1 < source.length && source[index + 1] != "]"
              range_pending = true
              ranges = true
            elsif !class_item.call(:character)
              return nil
            end
            if current == "[" || current == "&" || (current == "-" && !ranges)
              # Onigmo nests classes on [ and intersects them on &&, where JavaScript reads the characters.
              # A dash that is no range is escaped too, since Onigmo warns about one it must guess at.
              out << "\\" << current
            else
              out << current
            end
            index += 1
            next
          end
          case current
          when "["
            if source[index, 3] == "[^]"
              # Any character, as JavaScript reads an empty negated class.
              out << "[\\x00-\\u{10FFFF}]"
              index += 3
              next
            elsif source[index, 2] == "[]"
              # Nothing, as JavaScript reads an empty class.
              out << "(?!)"
              index += 2
              next
            end
            in_class = true
            last_atom = nil
            range_pending = false
            out << "["
            if source[index + 1] == "^"
              out << "^"
              index += 1
            end
          when "^" then out << "\\A"
          when "$" then out << "\\z"
          when "." then out << "[^\\n\\r\\u2028\\u2029]"
          when "{"
            finish = quantifier_end(source, index)
            return nil unless finish

            out << source[index..finish]
            index = finish
          when "}", "]" then return nil
          else out << current
          end
          index += 1
        end
        out
      end

      def match?(regex, text)
        # A value with an invalid byte matches no pattern.
        return false if text.include?(Values::INVALID)

        regex.match?(text)
      rescue ArgumentError, Encoding::CompatibilityError
        false
      end
    end
  end
end
