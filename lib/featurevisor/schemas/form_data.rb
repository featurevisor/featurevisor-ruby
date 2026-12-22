# frozen_string_literal: true

module Featurevisor
  module Schemas
    # Reads what a browser posts by a schema's types: names such as address.city or items[0].name nest, a name
    # given several times fills a list field, an empty text is absent, or nil for a nullable field, numbers
    # and booleans are read from their text, and names the schema does not describe are left out, as is any
    # that would reach an object's prototype. A list's rows come in index order, numbered from 0, so a form that
    # removed a row reads the rest in order, and every row posted stays: a row whose inputs were all empty is an
    # empty object, and an empty text named by its index in a list of values is an empty string.
    module FormData
      # What a number field reads: a decimal with a point and an exponent, as number inputs post them.
      NUMBER = /\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/
      # What an integer field reads: a sign and digits, so 55.000 or 1e3 stay text its type refuses.
      INTEGER = /\A[+-]?\d+\z/
      # Keys that lead to an object's prototype, which no name a form posts may reach.
      UNSAFE_KEYS = %w[__proto__ prototype constructor].freeze
      MAX_SAFE_INTEGER = 9_007_199_254_740_991
      # How deep a value read from names is settled, since a name can lead through a schema that comes back to
      # itself as far as its length allows.
      MAX_DEPTH = 1024
      # How many steps a name can have. A request chooses its names, and none of a form's goes deeper.
      MAX_STEPS = 256
      ABSENT = Values::ABSENT

      module_function

      # The names and texts, in the order given: a hash of names to lists of texts, as CGI.parse gives, a list of
      # name and text pairs, as URI.decode_www_form gives, which keeps the order a browser posted, or the raw
      # application/x-www-form-urlencoded body as text, read in the order it was posted.
      def entries_of(data)
        pairs = case data
                when Hash then data.flat_map { |name, texts| Array(texts).map { |text| [name, text] } }
                when String then body_pairs(data)
                when Array then data
                else
                  raise ArgumentError, "from_form_data takes a hash of names to lists of texts, a list of name and text pairs or a raw urlencoded body, not #{data.class}"
                end
        pairs.map { |name, text| [Values.text(name.to_s), Values.text(text.to_s)] }
      end

      # The pairs of a raw urlencoded body, decoded as a browser's URLSearchParams does: a plus is a space, a bad
      # escape stays as written, bytes that are not UTF-8 read as U+FFFD, and an empty pair names no field.
      def body_pairs(body)
        body.b.split("&").filter_map do |pair|
          next if pair.empty?

          name, text = pair.split("=", 2)
          [decode_body(name), decode_body(text || "")]
        end
      end

      def decode_body(text)
        text.tr("+", " ").gsub(/%\h\h/n) { |escape| escape[1, 2].hex.chr }.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
      end

      # The one kind every listed value has, so enum: [1, 2] reads as a number, or nil.
      def listed_type(values)
        kinds = values.compact.map { |value| Values.boolean?(value) ? "boolean" : (Values.number?(value) ? "number" : "other") }.uniq
        kinds.length == 1 && kinds.first != "other" ? kinds.first : nil
      end

      # The rules a field's text is read by: a nullable field's are its other branch's.
      def field_type(node, resolver)
        resolved = Engine.resolve_node(node, resolver)
        return nil unless resolved
        return resolved[:type] if resolved[:type].is_a?(String)
        return listed_type(resolved[:enum]) if resolved[:enum].is_a?(Array)
        return listed_type([resolved[:const]]) if resolved.key?(:const)

        if resolved[:oneOf].is_a?(Array)
          branch = Derived.non_null_branch(resolved, resolver)
          return branch[:type] if branch && branch[:type].is_a?(String)
        end
        nil
      end

      # Text from a form, read by the type it fills.
      def read_text(raw, type)
        if %w[integer number].include?(type)
          trimmed = Values.trim(raw)
          return raw unless (type == "integer" ? INTEGER : NUMBER).match?(trimmed)

          number = type == "integer" ? trimmed.to_i : trimmed.to_f
          # One a number cannot hold stays the text it was, which its rules refuse, rather than another number.
          return raw if type == "integer" ? number.abs > MAX_SAFE_INTEGER : !number.to_f.finite?

          whole = number.is_a?(Integer) || number == number.floor
          return whole && number.abs <= MAX_SAFE_INTEGER ? number.to_i : number
        end
        if type == "boolean"
          return true if %w[on true].include?(raw)
          return false if raw == "false"
        end
        raw
      end

      # A list as it is read: its rows by index, then those [] or a repeated name add, in the order they were
      # posted. Its rows are numbered from 0 in that order once everything is read.
      class Rows
        attr_reader :by_index, :added

        def initialize
          @by_index = {}
          @added = []
        end
      end

      def holder?(value)
        value.is_a?(Rows) || value.is_a?(Hash)
      end

      # Sets a value at a path, making the objects and lists on the way. With keep, an existing value stays. A
      # path whose steps do not fit what is there, such as an index into an object, sets nothing.
      def set_at(root, steps, value, keep = false)
        holder = root
        steps.each_with_index do |step, index|
          last = index == steps.length - 1
          following = steps[index + 1]
          child = lambda do |existing|
            holder?(existing) ? existing : (following && %i[index items].include?(following.kind) ? Rows.new : {})
          end
          if holder.is_a?(Rows)
            if step.kind == :items
              made = last ? value : child.call(nil)
              holder.added << made
              return if last

              holder = made
              next
            end
            return unless step.kind == :index

            existing = holder.by_index.fetch(step.index, ABSENT)
            if last
              holder.by_index[step.index] = value if !keep || existing.equal?(ABSENT)
              return
            end
            holder = holder.by_index[step.index] = child.call(existing)
            next
          end
          return if step.kind == :index || step.kind == :items

          key = step.kind == :key ? step.key : "*"
          existing = holder.fetch(key, ABSENT)
          if last
            holder[key] = value if !keep || existing.equal?(ABSENT)
            return
          end
          made = child.call(existing)
          holder[key] = made
          holder = made
        end
      end

      # A value as it was read, with each list's rows numbered from 0 in index order, then those added.
      def finish(value)
        case value
        when Rows
          rows = value.by_index.keys.sort.map { |index| finish(value.by_index[index]) }
          rows + value.added.map { |row| finish(row) }
        when Hash
          value.each { |key, item| value[key] = finish(item) }
        else value
        end
      end

      # Keeps the row of objects an empty input sits in, so a row whose inputs were all empty is still posted.
      def keep_row(root, steps, node, resolver)
        (steps.length - 1).downto(0) do |finish|
          next unless steps[finish].kind == :index

          row = steps[0..finish]
          located = Store.locate(resolver, node, row)
          if located && Derived.object_node?(Engine.resolve_node(located.node, resolver))
            set_at(root, row, {}, true)
            return
          end
        end
      end

      def above?(above, self_node)
        above.any? { |each| each.equal?(self_node) || (each.is_a?(String) && each == self_node) }
      end

      # Settles a value read from a form by its schema. A row of objects no input named reads as {}, so every
      # row keeps its index, while other lists close their gaps. An unchecked box reads as false, and a
      # required list with nothing chosen as [], since neither sends anything. That holds at every depth, so
      # an object nothing was sent for holds them too, unless it is one of the objects around it, as in a schema
      # that references itself. An optional one is filled only when that is all it requires, so one that needs
      # a text field stays absent. above names those objects: a schema by its hash, which a view's copies
      # keep, and any other object by itself.
      def settle(node, value, resolver, above = [], absent = false, depth = 0)
        return value if depth > MAX_DEPTH

        resolved = Engine.resolve_node(node, resolver, value)
        rules = resolved && Derived.non_null_branch(resolved, resolver, value)
        if value.is_a?(Array)
          items = rules && rules[:type] == "array" ? rules[:items] : nil
          return value.map { |row| settle(items, row, resolver, above, false, depth + 1) }
        end
        self_node = rules && (rules[:hash] || rules)
        return value if !value.is_a?(Hash) || !rules || (absent && above?(above, self_node))

        inside = above + [self_node]
        properties = Engine.named_fields(rules[:properties], resolver)
        required = rules[:required].is_a?(Array) ? rules[:required] : []
        value.keys.each do |key|
          child = properties.key?(key) ? properties[key] : rules[:additionalProperties]
          value[key] = settle(child, value[key], resolver, inside, false, depth + 1)
        end
        properties.each do |key, property|
          next if value.key?(key)

          type = field_type(property, resolver)
          if type == "boolean"
            value[key] = false
          elsif type == "array" && required.include?(key)
            value[key] = []
          elsif type == "object"
            filled = settle(property, {}, resolver, inside, true, depth + 1)
            # An optional object is filled only when what it fills in is all it needs, so one with a
            # required text field nobody sent stays absent rather than failing.
            resolved_property = Engine.resolve_node(property, resolver)
            needs = resolved_property && Derived.non_null_branch(resolved_property, resolver)&.[](:required)
            if !filled.empty? && (required.include?(key) || !needs.is_a?(Array) || needs.all? { |name| filled.key?(name.to_s) })
              value[key] = filled
            end
          end
        end
        value
      end

      # What a handle's schema reads from the names and texts of form data, in the order given.
      def read(node, data, resolver)
        read_entries(node, entries_of(data), resolver)
      end

      def read_entries(node, entries, resolver)
        result = {}
        entries.each do |name, raw|
          steps = Paths.parse_known(name, MAX_STEPS)
          next if steps.empty? || steps.length > MAX_STEPS || steps.any? { |step| step.kind == :key && UNSAFE_KEYS.include?(step.key) }

          field = Store.locate(resolver, node, steps)
          next unless field

          if raw.empty?
            # Clearing a nullable field is how a form sets it to null.
            if Derived.takes_null?(field.node, resolver) && field_type(field.node, resolver) != "array"
              set_at(result, steps, nil)
            # A list's item is a value, so an empty one keeps its place.
            elsif steps.last.kind == :index && !Derived.object_node?(Engine.resolve_node(field.node, resolver))
              set_at(result, steps, "")
            else
              keep_row(result, steps, node, resolver)
            end
            next
          end
          resolved = Engine.resolve_node(field.node, resolver)
          # A name given several times, or written tags[], fills a list field.
          if resolved && resolved[:type] == "array" && steps.last.kind != :items
            steps += [Paths::ITEMS]
            field = Store.locate(resolver, node, steps)
            next unless field
          end
          set_at(result, steps, read_text(raw, field_type(field.node, resolver)))
        end
        settle(node, finish(result), resolver)
      end
    end
  end
end
