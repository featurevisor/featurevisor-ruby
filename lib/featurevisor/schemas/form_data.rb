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
      ABSENT = Values::ABSENT
      # Where a name leads, with its node as a form reads its text.
      Found = Struct.new(:node)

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

      # The kind several branches' texts are read as: the one they all have, or nil where they differ.
      def agreed_kind(kinds)
        first = kinds.first
        return %w[object array].include?(first) ? nil : first if kinds.all? { |kind| kind == first }

        kinds.all? { |kind| %w[integer number].include?(kind) } ? "number" : nil
      end

      # The kind of value a field's text fills. A nullable field's is its other branch's, and that of a oneOf of
      # several, such as choices written as constants, is the kind they all have. `seen` holds the nodes on the way,
      # so a schema that comes back to itself stops.
      def field_type(node, resolver, seen = [])
        resolved = Engine.resolve_node(node, resolver)
        return nil if resolved.nil? || seen.any? { |each| each.equal?(resolved) }
        return resolved[:type] if resolved[:type].is_a?(String)
        return listed_type(resolved[:enum]) if resolved[:enum].is_a?(Array)
        return listed_type([resolved[:const]]) if resolved.key?(:const)
        return nil unless resolved[:oneOf].is_a?(Array)

        inside = seen + [resolved]
        branches = resolved[:oneOf].filter_map { |branch| Engine.resolve_node(branch, resolver) }
                                   .reject { |branch| branch.key?(:const) && branch[:const].nil? }
        kinds = branches.map { |branch| field_type(branch, resolver, inside) }
        return nil if kinds.empty?

        kinds.length == 1 ? kinds.first : agreed_kind(kinds)
      end

      # Text from a form, read by the type it fills.
      def read_text(raw, type)
        if %w[integer number].include?(type)
          trimmed = Values.trim(raw)
          return raw unless (type == "integer" ? INTEGER : NUMBER).match?(trimmed)
          # Turning digits into a number takes time with the square of their count, and no number that fits has more.
          return raw if type == "integer" && trimmed.sub(/\A[+-]?0*/, "").length > 16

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

      # Keeps the row of objects an empty input sits in, so a row whose inputs were all empty is still posted. A row
      # that can be null is the object of its other branch.
      def keep_row(root, steps, find, resolver)
        (steps.length - 1).downto(0) do |finish|
          next unless steps[finish].kind == :index

          row = steps[0..finish]
          located = find.call(row)
          rules = located && Engine.resolve_node(located.node, resolver)
          if rules && Derived.object_node?(Derived.non_null_branch(rules, resolver))
            set_at(root, row, {}, true)
            return
          end
        end
      end

      # The rules a node has for a value: with the mutations that match it applied, through references, the
      # variant the value chooses and a nullable one's other branch, as validating walks them.
      def rules_for(node, value, resolver, adjust)
        current = adjust.call(node, value)
        (Engine::MAX_REFERENCE_DEPTH + 1).times do
          return nil unless current.is_a?(Hash)

          following = if current[:schema].is_a?(String)
                        Engine.reference_of(current, resolver)
                      else
                        Variants.variant_for(current, value, resolver) || Derived.nullable_of(current, resolver, value)
                      end
          return current unless following

          current = adjust.call(following, value)
        end
        nil
      end

      def above?(above, self_node)
        above.any? { |each| each.equal?(self_node) || (each.is_a?(String) && each == self_node) }
      end

      # Settles a value read from a form by its schema. A row of objects no input named reads as {}, so every
      # row keeps its index, while other lists close their gaps. An unchecked box reads as false, and a
      # required list with nothing chosen as [], since neither sends anything. That holds at every depth, so a
      # required object nothing was sent for holds them too, unless it is one of the objects around it, as in a
      # schema that references itself. An optional object nothing was sent for stays absent, whatever it requires.
      # above names those objects: a schema by its hash, which a view's copies keep, and any other object by itself.
      def settle(node, value, resolver, adjust, above = [], absent = false, depth = 0)
        return value if depth > MAX_DEPTH

        rules = rules_for(node, value, resolver, adjust)
        if value.is_a?(Array)
          items = rules && rules[:type] == "array" ? rules[:items] : nil
          return value.map { |row| settle(items, row, resolver, adjust, above, false, depth + 1) }
        end
        self_node = rules && (rules[:hash] || rules)
        return value if !value.is_a?(Hash) || !rules || (absent && above?(above, self_node))

        inside = above + [self_node]
        properties = Engine.named_fields(rules[:properties], resolver)
        required = rules[:required].is_a?(Array) ? rules[:required] : []
        value.keys.each do |key|
          child = properties.key?(key) ? properties[key] : rules[:additionalProperties]
          value[key] = settle(child, value[key], resolver, adjust, inside, false, depth + 1)
        end
        properties.each do |key, property|
          next if value.key?(key)

          type = field_type(property, resolver)
          # Only a box reads a missing answer as false: a question that allows true and false stays missing.
          if Derived.render_as(property, resolver) == "boolean"
            value[key] = false
          elsif type == "array" && required.include?(key)
            value[key] = []
          elsif type == "object" && required.include?(key)
            filled = settle(property, {}, resolver, adjust, inside, true, depth + 1)
            value[key] = filled unless filled.empty?
          end
        end
        value
      end

      # Where each row a reading kept sits once its list is numbered from 0, by the index it was posted under, so the
      # next reading finds each row's value.
      def places_of(value)
        if value.is_a?(Rows)
          order = value.by_index.keys.sort
          at = {}
          order.each do |index|
            inner = places_of(value.by_index[index])
            at[index] = inner if inner
          end
          return { rows: { place: order.each_with_index.to_h, at: at } }
        end
        return nil unless value.is_a?(Hash)

        keys = {}
        value.each do |key, item|
          inner = places_of(item)
          keys[key] = inner if inner
        end
        keys.empty? ? nil : { keys: keys }
      end

      # A name's steps with each index as the place its row has in the last reading, whose rows are numbered from
      # 0, so the row's value is found. A row the last reading did not keep has no value, and reads as any row does.
      def placed_steps(steps, places)
        at = places
        steps.map do |step|
          case step.kind
          when :key
            at = at && at[:keys] ? at[:keys][step.key] : nil
            step
          when :index
            rows = at && at[:rows]
            position = rows ? rows[:place][step.index] : nil
            at = rows ? rows[:at][step.index] : nil
            if position.nil? then Paths::ITEMS
            elsif position == step.index then step
            else Paths::Step.new(:index, nil, position)
            end
          else
            at = nil
            step
          end
        end
      end

      # A node as a form reads its text: with what its keywords read answered, such as a list of choices.
      def described(node, read, around)
        read && node.is_a?(Hash) && !Keywords.read_keywords(node).empty? ? Keywords.describe_node(node, read, around) : node
      end

      # What a handle's schema reads from the names and texts of form data, in the order given.
      def read(node, data, resolver)
        read_entries(node, entries_of(data), resolver, Store::Walk.new(ABSENT, 0, ->(each, _value) { each }, false)).first
      end

      # Each name is found as validating walks to it: every row and open value under the mutations its own value
      # brings, and a variant's field by the variant the value chooses. walk holds the last reading, the mutations
      # that match it, where its rows sit and what keywords read. Gives the value and where its rows sit.
      def read_entries(node, entries, resolver, walk, rows = nil, read = nil)
        result = {}
        adjust = walk.adjust
        find = lambda do |steps|
          found = Store.locate(resolver, node, placed_steps(steps, rows), nil, Store::Walk.new(walk.value, 0, adjust, false))
          found && Found.new(described(found.node, read, found.around))
        end
        entries.each do |name, raw|
          steps = Paths.parse_known(name, Paths::MAX_STEPS)
          next if steps.empty? || steps.length > Paths::MAX_STEPS || steps.any? { |step| step.kind == :key && UNSAFE_KEYS.include?(step.key) }

          field = find.call(steps)
          next unless field

          if raw.empty?
            # Clearing a nullable field is how a form sets it to null.
            if Derived.takes_null?(field.node, resolver) && field_type(field.node, resolver) != "array"
              set_at(result, steps, nil)
            # A list's item is a value, so an empty one keeps its place.
            elsif steps.last.kind == :index && !Derived.object_node?(Engine.resolve_node(field.node, resolver))
              set_at(result, steps, "")
            else
              keep_row(result, steps, find, resolver)
            end
            next
          end
          type = field_type(field.node, resolver)
          # A name given several times, or written tags[], fills a list field.
          if type == "array" && steps.last.kind != :items
            steps += [Paths::ITEMS]
            field = find.call(steps)
            next unless field

            type = field_type(field.node, resolver)
          end
          set_at(result, steps, read_text(raw, type))
        end
        places = places_of(result)
        [settle(node, finish(result), resolver, adjust), places]
      end
    end
  end
end
