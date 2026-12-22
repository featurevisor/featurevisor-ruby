# frozen_string_literal: true

module Featurevisor
  module Schemas
    # Reads what a browser posts by a schema's types: names such as address.city or items[0].name nest, a name
    # given several times fills a list field, an empty text is absent, or nil for a nullable field, numbers
    # and booleans are read from their text, and names the schema does not describe are left out. So is a
    # name with an index no smaller than the number of entries, and one that would leave the lists more gaps
    # than that number, since no form sends either.
    module FormData
      NUMBER = /\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/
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
          return raw unless NUMBER.match?(trimmed)

          number = Float(trimmed)
          whole = number.finite? && number == number.floor
          # One a number cannot hold stays the text it was, which its rules refuse, rather than another number.
          held = type == "integer" && whole ? number.abs <= MAX_SAFE_INTEGER : number.finite?
          return raw unless held

          return whole && number.abs <= MAX_SAFE_INTEGER ? number.to_i : number
        end
        if type == "boolean"
          return true if %w[on true].include?(raw)
          return false if raw == "false"
        end
        raw
      end

      # The key a step names in the object or list it sits in.
      def key_of(step)
        case step.kind
        when :index then step.index
        when :key then step.key
        else "*"
        end
      end

      # The value of a key in a container the value is being built in, or ABSENT.
      def own_value(container, key)
        if container.is_a?(Array) then key.is_a?(Integer) && key < container.length ? container[key] : ABSENT
        elsif container.is_a?(Hash) then container.fetch(key.to_s, ABSENT)
        else ABSENT
        end
      end

      def put(container, key, value)
        if container.is_a?(Array)
          return unless key.is_a?(Integer)

          # Gaps hold nothing, which a list closes unless its rows are objects.
          container.fill(ABSENT, container.length...key) if key > container.length
          container[key] = value
        else
          container[key.to_s] = value
        end
      end

      # Sets a value at a path, making the objects and lists on the way. With keep, an existing value stays.
      # A path that would leave more gaps in the lists on its way than room has left sets nothing, so a few
      # names never fill millions of rows.
      def set_at(root, steps, value, room, keep = false)
        # The gaps the path leaves in the lists it passes and those it makes, before anything is set.
        gaps = 0
        at = root
        steps.each do |step|
          length = at.is_a?(Array) ? at.length : 0
          gaps += step.index - length if step.kind == :index && step.index > length
          at = step.kind == :items ? ABSENT : own_value(at, key_of(step))
        end
        return if gaps > room[0]

        room[0] -= gaps
        container = root
        steps.each_with_index do |step, index|
          last = index == steps.length - 1
          following = steps[index + 1]
          make_child = -> { following && %i[index items].include?(following.kind) ? [] : {} }
          if step.kind == :items
            if last
              container << value
            else
              child = make_child.call
              container << child
              container = child
            end
            next
          end
          key = key_of(step)
          if last
            put(container, key, value) if !keep || own_value(container, key).equal?(ABSENT)
          else
            existing = own_value(container, key)
            child = existing.is_a?(Hash) || existing.is_a?(Array) ? existing : make_child.call
            put(container, key, child)
            container = child
          end
        end
      end

      # Keeps the row an empty input sits in, so the rows after it keep their indices.
      def keep_row(root, steps, node, resolver, room)
        # One walk along the path, noting what each row's place holds, so the last row of objects is found in one pass.
        rows = {}
        Store.locate(resolver, node, steps) { |index, reached| rows[index] = reached if steps[index].kind == :index }
        rows.keys.reverse_each do |finish|
          next unless Derived.object_node?(Engine.resolve_node(rows[finish], resolver))

          set_at(root, steps[0..finish], {}, room, true)
          return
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
          rows = Derived.object_node?(Engine.resolve_node(items, resolver))
          list = []
          value.each do |item|
            next if item.equal?(ABSENT) && !rows

            list << settle(items, item.equal?(ABSENT) ? {} : item, resolver, above, false, depth + 1)
          end
          return list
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
        result = {}
        entries = entries_of(data)
        room = [entries.length]
        entries.each do |name, raw|
          steps = Paths.parse_known(name, MAX_STEPS)
          next if steps.empty? || steps.length > MAX_STEPS || steps.any? { |step| step.kind == :index && step.index >= entries.length }

          field = Store.locate(resolver, node, steps)
          next unless field

          if raw.empty?
            # Clearing a nullable field is how a form sets it to null.
            if Derived.takes_null?(field.node, resolver) && field_type(field.node, resolver) != "array"
              set_at(result, steps, nil, room)
            else
              keep_row(result, steps, node, resolver, room)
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
          set_at(result, steps, read_text(raw, field_type(field.node, resolver)), room)
        end
        settle(node, result, resolver)
      end
    end
  end
end
