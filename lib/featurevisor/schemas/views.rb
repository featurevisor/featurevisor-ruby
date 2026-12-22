# frozen_string_literal: true

module Featurevisor
  module Schemas
    # What a handle's members describe with an input: rules with every matching mutation applied, at every
    # depth, what they read, and what changes when a field does.
    module Views
      ABSENT = Values::ABSENT
      # The part of a node that a mutation's operation writes: the field it writes into, relative to the
      # mutation's node, the object that field sits in, what the field's node holds where nothing matches, the
      # path left inside it, the node as the operation writes it, and the schemas its path goes past.
      Written = Struct.new(:at, :owner, :before, :rest, :part, :past)
      Write = Struct.new(:mutation, :operation, :written)
      # The keywords that list an object's fields, so a change to one changes those fields rather than the object.
      LISTS_FIELDS = %w[required dependentRequired].freeze

      module_function

      # Applies a node's mutations whose conditions match the value at it, in the schema's package
      # evaluation. A node whose mutations cannot be applied stays as it is, since a view describes a form and
      # validating reports the failure. In a validation, fail_closed, a condition that fails is raised
      # instead, so the walk stops: the value fails closed, and nothing words issues the caller never gets.
      def adjuster(match, resolver, fail_closed = false, memo = nil)
        lambda do |node, value|
          next node unless Engine.mutations?(node)

          begin
            matched = Engine.matching_mutations(node, value, match, memo)
          rescue *Modules::CAUGHT
            raise if fail_closed

            next node
          end
          begin
            Engine.mutated_rules(node, matched, resolver)
          rescue StandardError
            node
          end
        end
      end

      # An adjuster that asks once for each node and value, in a cache the view holds. Every field of a form
      # walks from the schema's root, so without it each would match all of the root's mutations again.
      def adjust_once(adjust, known)
        lambda do |node, value|
          next node unless node.is_a?(Hash) && node[:mutations].is_a?(Array)

          by_value = (known[node] ||= [{}.compare_by_identity, {}])
          table = value.is_a?(Hash) || value.is_a?(Array) ? by_value.first : by_value.last
          table.key?(value) ? table[value] : (table[value] = adjust.call(node, value))
        end
      end

      # Applies the mutations that always apply, for what describes a schema without an input.
      def always(resolver)
        adjuster(->(conditions, _reader) { conditions == "*" }, resolver)
      end

      # Whether a schema has mutations that always apply, at any depth, which the build could not apply itself.
      def always_changes?(node, resolver)
        some_node(node, resolver, lambda do |each|
          each[:mutations].is_a?(Array) && each[:mutations].any? { |mutation| mutation.is_a?(Hash) && mutation[:conditions] == "*" }
        end)
      end

      # A node with each child mapped: a property with its key, the items and an open object's values with []
      # and *, and a oneOf branch with none. A node whose children all map to themselves is the node itself,
      # so only what changes is copied.
      def map_children(node)
        copy = nil
        if node[:properties].is_a?(Hash)
          changed = false
          mapped = node[:properties].to_h do |key, child|
            found = yield(child, key.to_s, nil)
            changed ||= !found.equal?(child)
            [key, found]
          end
          if changed
            copy = node.dup
            copy[:properties] = mapped
          end
        end
        if node[:items].is_a?(Hash)
          found = yield(node[:items], nil, "[]")
          unless found.equal?(node[:items])
            copy ||= node.dup
            copy[:items] = found
          end
        end
        if node[:additionalProperties].is_a?(Hash)
          found = yield(node[:additionalProperties], nil, "*")
          unless found.equal?(node[:additionalProperties])
            copy ||= node.dup
            copy[:additionalProperties] = found
          end
        end
        if node[:oneOf].is_a?(Array)
          changed = false
          branches = node[:oneOf].map do |branch|
            found = yield(branch, nil, nil)
            changed ||= !found.equal?(branch)
            found
          end
          if changed
            copy ||= node.dup
            copy[:oneOf] = branches
          end
        end
        copy || node
      end

      # The keys of the schemas a node references, one through another and through a nullable one's branch,
      # in a view or outside one.
      def references_of(node, resolver)
        return [] unless node.is_a?(Hash)

        if node[:oneOf].is_a?(Array)
          branches = node[:oneOf].reject { |branch| branch.is_a?(Hash) && branch.key?(:const) && branch[:const].nil? }
          return branches.length == 1 ? references_of(branches.first, resolver) : []
        end
        keys = (node[Engine::INLINED] || []).dup
        current = node
        while current.is_a?(Hash) && current[:schema].is_a?(String) && !keys.include?(current[:schema])
          keys << current[:schema]
          current = Engine.reference_of(current, resolver)
        end
        keys
      end

      # A node's subtree for a value, with the matching mutations applied at every node for the value there,
      # and what its keywords read in their place. References are inlined, so each use of a schema, such as a
      # billing and a shipping address, resolves for its own value. Items and the values of an open object
      # resolve for no value, since each is its own, and keep every variant to choose from, as a node does
      # outside a view. read is nil for a schema that reads nothing, whose nodes hold their values, around is
      # the object the node's value sits in, and open whether the node stands for no one value.
      def resolve_tree(node, value, adjust, resolver, read = nil, around = nil, open = false, seen = [])
        adjusted = adjust.call(node, value)
        return adjusted unless adjusted.is_a?(Hash)

        current = if read && (!Keywords.read_keywords(adjusted).empty? || Keywords.default_read?(adjusted))
                    Keywords.describe_node(adjusted, read, around)
                  else
                    adjusted
                  end
        key = current[:schema]
        variant = open || key.is_a?(String) ? nil : Variants.variant_for(current, value, resolver)
        return resolve_tree(variant, value, adjust, resolver, read, around, open, seen) if variant

        unless key.is_a?(String)
          # What the value's own keys bring is required of it as any key is.
          current = current.merge(required: Engine.required_keys(current, value).keys) if current[:dependentRequired].is_a?(Hash)
          return map_children(current) do |child, name, many|
            child_value = many ? ABSENT : (name ? Values.child_of(value, name) : value)
            # A field's and an open value's is this object. An item's is the one around its list.
            resolve_tree(child, child_value, adjust, resolver, read, !name.nil? || many == "*" ? value : around, open || !many.nil?, seen)
          end
        end
        target = seen.include?(key) ? nil : Engine.reference_of(current, resolver)
        return current unless target

        inner = resolve_tree(target, value, adjust, resolver, read, around, open, seen + [key])
        # The reference's own annotations win over the referenced schema's, as they do outside a view.
        inner.merge(annotations: (inner[:annotations] || {}).merge(current[:annotations] || {}),
                    Engine::INLINED => [key] + (inner[Engine::INLINED] || []))
      end

      # Whether a value a mutation writes holds a keyword that reads, at any depth.
      def writes_reads?(value)
        return value.any? { |item| writes_reads?(item) } if value.is_a?(Array)
        return false unless value.is_a?(Hash)

        !Keywords.read_keywords(value).empty? || Keywords.default_read?(value) || value.each_value.any? { |item| writes_reads?(item) }
      end

      # Whether a mutation's operation can leave a keyword that reads: one it writes, or one in a node it writes.
      def operation_reads?(operation)
        path = operation[:path]
        value = operation[:value]
        last = path.is_a?(Array) ? path.last : nil
        writes_reads?(value) ||
          (value.is_a?(Hash) && (Keywords::READ_KEYWORDS.map(&:to_s).include?(last) || last == "default")) ||
          (last == "annotations" && Keywords.default_read?({ annotations: value }))
      end

      # Whether a test holds for a node or any under it, at any depth and through references.
      def some_node(node, resolver, test, seen = [])
        return false unless node.is_a?(Hash)
        return true if test.call(node)

        key = node[:schema]
        if key.is_a?(String) && !seen.include?(key)
          seen << key
          return true if some_node(Engine.reference_of(node, resolver), resolver, test, seen)
        end
        # A walk that only looks goes through the children without copying any.
        if node[:properties].is_a?(Hash)
          node[:properties].each_value { |child| return true if some_node(child, resolver, test, seen) }
        end
        return true if node[:items].is_a?(Hash) && some_node(node[:items], resolver, test, seen)
        return true if node[:additionalProperties].is_a?(Hash) && some_node(node[:additionalProperties], resolver, test, seen)

        node[:oneOf].is_a?(Array) && node[:oneOf].any? { |branch| some_node(branch, resolver, test, seen) }
      end

      # Whether a node's own keywords or default are read, or can be once one of its mutations matches.
      def holds_reads?(node)
        !Keywords.read_keywords(node).empty? || Keywords.default_read?(node) ||
          (node[:mutations].is_a?(Array) && node[:mutations].any? { |mutation| mutation.is_a?(Hash) && mutation[:operations].is_a?(Array) && mutation[:operations].any? { |operation| operation.is_a?(Hash) && operation_reads?(operation) } })
      end

      # Whether any keyword of a node, at any depth and through references, or any default beside them, is
      # read rather than written, or can be once a mutation matches, so what describes the node depends on the context.
      def reads_values?(node, resolver)
        some_node(node, resolver, ->(each) { holds_reads?(each) })
      end

      # What a schema reads from outside its value: conditions to answer, and sources to read.
      OutsideReads = Struct.new(:conditions, :sources)

      # The parts of a source that read outside the value: an attribute or a variable, and a lookup's table and key.
      def outside_sources(source, into)
        return unless source.is_a?(Hash) && !source[:input].is_a?(String)

        if source[:lookup].is_a?(Hash)
          outside_sources(source[:lookup], into) unless source[:lookup][:table].is_a?(Hash)
          outside_sources(source[:key], into)
          return
        end
        into << source
      end

      # The leaves of conditions that read outside the value, each alone, and the sources compared with it.
      def outside_leaves(conditions, reads)
        tree = Engine.condition_tree(conditions)
        return tree.each { |each| outside_leaves(each, reads) } if tree.is_a?(Array)

        if tree.is_a?(String)
          reads.conditions << tree unless tree == "*"
          return
        end
        return unless tree.is_a?(Hash)

        groups = %i[and or not].select { |group| tree.key?(group) }
        groups.each { |group| outside_leaves(tree[group], reads) }
        return unless groups.empty?

        from = tree[:valueFrom]
        if tree[:input].is_a?(String)
          # The value's own side is the input, so only the other side reads outside.
          outside_sources(from, reads.sources)
        elsif from.is_a?(Hash) && from[:input].is_a?(String)
          # Compared with a field, so what the leaf's own side reads is what can change.
          if tree[:attribute].is_a?(String) then reads.sources << { attribute: tree[:attribute] }
          elsif tree[:variable].is_a?(String)
            reads.sources << (tree[:feature].nil? ? { variable: tree[:variable], path: tree[:path] } : { feature: tree[:feature], variable: tree[:variable], path: tree[:path] })
          end
        else
          reads.conditions << tree
        end
      end

      # What a schema reads from outside its value, at any depth, through references and what its mutations write:
      # the leaves of its mutations' and issue entries' conditions, each alone, and every attribute, variable or
      # table its keywords, defaults and entries' params read. Answering them tells whether the same value could
      # validate otherwise, without the context itself.
      def outside_reads_of(node, resolver)
        reads = OutsideReads.new([], [])
        seen = []
        collect = lambda do |each|
          next false if seen.any? { |held| held.equal?(each) }

          seen << each
          Keywords.read_keywords(each).each { |keyword| outside_sources(each[keyword], reads.sources) }
          outside_sources(each[:annotations][:default], reads.sources) if Keywords.default_read?(each)
          [each[:mutations], each[:issues]].each do |list|
            next unless list.is_a?(Array)

            list.each do |entry|
              next unless entry.is_a?(Hash)

              outside_leaves(entry[:conditions], reads)
              entry[:params].each_value { |param| outside_sources(param, reads.sources) } if entry[:params].is_a?(Hash)
            end
          end
          writes_of(each, resolver).each { |write| some_node(write.written.part, resolver, collect) if write.written.part.is_a?(Hash) }
          false
        end
        some_node(node, resolver, collect)
        reads
      end

      # Whether a node's answers follow the context, at any depth and through references: through what its
      # keywords read, or through a condition of its mutations or issues that reads more than the value validated.
      def follows_context?(node, resolver)
        some_node(node, resolver, lambda do |each|
          holds_reads?(each) || [each[:mutations], each[:issues]].any? do |list|
            list.is_a?(Array) && list.any? { |entry| entry.is_a?(Hash) && Engine.reads_outside?(entry[:conditions]) }
          end
        end)
      end

      # A copy of values with a value at a path, so the fields around it read as they will. [] and * name no one place.
      def place(values, steps, value)
        return value if steps.empty?

        step = steps.first
        rest = steps[1..]
        case step.kind
        when :key
          child = Values.child_of(values, step.key)
          held = place(child, rest, value)
          # Values that hold it already stay as they are, so what is kept of them serves this field too.
          return values if values.is_a?(Hash) && Values.held?(held, child) && values.key?(step.key) != held.equal?(ABSENT)

          copy = values.is_a?(Hash) ? values.dup : {}
          # A field with no value is not there, as it is not in a form's state.
          held.equal?(ABSENT) ? copy.delete(step.key) : copy[step.key] = held
          copy
        when :index
          length = values.is_a?(Array) ? values.length : 0
          child = values.is_a?(Array) ? values.fetch(step.index, ABSENT) : ABSENT
          held = place(child, rest, value)
          return values if step.index < length && Values.held?(held, child)

          list = values.is_a?(Array) ? values.dup : []
          list[step.index] = held.equal?(ABSENT) ? nil : held
          list
        else values
        end
      end

      # The rows a path may name past the end of a list, since a form adds rows one at a time.
      MAX_GAP = 1024

      # Whether a path is too long, or names a row too far past the end of a list in values, to be placed. Its field
      # is then validated alone. An index from a request can name any row.
      def beyond?(values, steps)
        return true if steps.length > Paths::MAX_STEPS

        steps.each do |step|
          case step.kind
          when :key then values = Values.child_of(values, step.key)
          when :index
            length = values.is_a?(Array) ? values.length : 0
            return true if step.index > length + MAX_GAP

            values = values.is_a?(Array) ? values.fetch(step.index, ABSENT) : ABSENT
          else return false
          end
        end
        false
      end

      # A key joined to a path, quoted in brackets where a path would read it otherwise.
      def join_key(at, key)
        Paths.join_key(at, key.to_s)
      end

      # A dot path, as conditions and entries write the fields they read, from a node's path, written as field takes
      # paths, a key quoted where a path would read it otherwise.
      def join_dots(at, path)
        path.split(".", -1).reduce(at) { |joined, key| Paths.join_key(joined, key) }
      end

      # A path relative to a node joined to the node's, written already: dots between keys, and none before [] or a
      # key quoted in brackets. An empty path is the node's own.
      def join_read(at, path)
        return at + path if at.empty? || path.empty? || path.start_with?("[")

        "#{at}.#{path}"
      end

      # The fields, relative to a node, that its rules read beside the one they judge: those the conditions
      # of its mutations and issues name, those that bring others through dependentRequired, and those a
      # keyword looks up its value by, at any depth and through references, as field takes paths:
      # accountType, address.country or items[].room.
      def reads_of(node, resolver)
        reads = {}
        add = ->(read) { reads[read] = true }
        visit = lambda do |current, at, seen, owner|
          next unless current.is_a?(Hash)

          # A lookup's key is a field beside this one, which nothing names from the field itself.
          if owner
            Keywords.read_keywords(current).each { |keyword| Keywords.inputs_of_source(current[keyword]) { |path| add.call(join_dots(owner, path)) } }
          end
          [current[:mutations], current[:issues]].each do |list|
            next unless list.is_a?(Array)

            list.each do |entry|
              Engine.inputs_of(entry.is_a?(Hash) ? entry[:conditions] : nil) { |path| add.call(join_dots(at, path)) }
            end
          end
          # What a mutation writes reads once it matches, as what the node holds does.
          writes_of(current, resolver).each do |write|
            visit.call(write.written.part, join_read(at, write.written.at), seen, owner_of(at, write.written, owner))
          end
          # What tells variants apart is read, to know which fields there are.
          variants = Variants.variants_of(current, resolver)
          add.call(join_key(at, variants.key)) if variants
          # A key that brings others is read, to know whether they are required.
          current[:dependentRequired].each_key { |trigger| add.call(join_key(at, trigger)) } if current[:dependentRequired].is_a?(Hash)
          key = current[:schema]
          visit.call(Engine.reference_of(current, resolver), at, seen + [key], owner) if key.is_a?(String) && !seen.include?(key)
          map_children(current) do |child, name, many|
            visit.call(child, name ? join_key(at, name) : many == "[]" ? "#{at}[]" : many ? join_read(at, many) : at, seen, name || many == "*" ? at : owner)
            child
          end
        end
        visit.call(node, "", [], nil)
        reads.keys
      end

      # Follows an operation's path through properties, items and references to the field it writes into.
      def written_by(operation, node, resolver)
        path = operation[:path]
        at = ""
        owner = nil
        before = node
        index = 0
        past = []
        while index < path.length
          following = path[index + 1]
          passed = []
          each = before
          while each.is_a?(Hash) && each[:schema].is_a?(String)
            each = Engine.reference_of(each, resolver)
            break if !each.is_a?(Hash) || passed.any? { |seen| seen.equal?(each) }

            passed << each
            past << { at: at, node: each }
          end
          before = Engine.follow_node(before, resolver)
          if path[index] == "properties" && following.is_a?(String)
            owner = at
            at = join_key(at, following)
            before = Engine.child(Engine.child(before, :properties), following.to_sym)
            index += 2
          elsif path[index] == "items"
            at = "#{at}[]"
            before = Engine.child(before, :items)
            index += 1
          elsif path[index] == "oneOf" && following.is_a?(Integer)
            # A branch's fields sit where the node's do.
            branches = Engine.child(before, :oneOf)
            before = branches.is_a?(Array) ? branches[following] : nil
            index += 2
          else break
          end
        end
        rest = path[index..]
        part = operation[:value]
        rest.reverse_each do |key|
          part = key.is_a?(String) ? { key.to_sym => part } : [part]
        end
        Written.new(at, owner, before, rest, part, past)
      end

      # Every operation of a node's mutations, with its mutation and what it writes.
      def writes_of(node, resolver)
        writes = []
        return writes unless node[:mutations].is_a?(Array)

        node[:mutations].each do |mutation|
          next unless mutation.is_a?(Hash) && mutation[:operations].is_a?(Array)

          mutation[:operations].each do |operation|
            writes << Write.new(mutation, operation, written_by(operation, node, resolver)) if operation.is_a?(Hash) && operation[:path].is_a?(Array)
          end
        end
        writes
      end

      # The object around the field an operation writes into, whose fields a lookup there reads.
      def owner_of(at, written, owner)
        written.owner.nil? ? owner : join_read(at, written.owner)
      end

      # The names a value lists, a string, strings, or the lists of a map, for a change to what is required.
      def names_in(value, into)
        case value
        when String then into << value unless into.include?(value)
        when Array then value.each { |item| names_in(item, into) }
        when Hash then value.each_value { |item| names_in(item, into) }
        end
      end

      # The fields, relative to a node, that one of its mutation's operations changes: the field it writes
      # into, or for a change to what that object requires, every field it names. One that sets or removes a
      # whole list changes every field the list can hold too, whether the node, another mutation or a schema
      # it reaches into put it there. A change to messages changes no rule.
      def changed_fields(operation, written, listed, resolver)
        keyword = written.rest.first
        if LISTS_FIELDS.include?(keyword)
          names = []
          names_in(operation[:value], names)
          if %w[set remove].include?(operation[:op])
            names_in(Engine.child(written.before, keyword.to_sym), names)
            listed.call(written.at, keyword).each { |other| names_in(other, names) }
            # A change to one use of a schema comes after the schema's own, so it undoes those too.
            written.past.each do |passed|
              writes_of(passed[:node], resolver).each do |write|
                names_in(write.operation[:value], names) if join_read(passed[:at], write.written.at) == written.at && write.written.rest.first == keyword
              end
            end
          end
          return names.map { |name| join_key(written.at, name) }
        end
        written.at.empty? ? [] : [written.at]
      end

      # Which fields, relative to a node, to validate again when another changes: for each field the
      # conditions of a mutation or an issue entry read, at any depth and through references, the fields that
      # mutation changes and the field that entry reports at, whether its conditions match now or not, as
      # reads_of writes paths. An entry's params read too, since its message words what they read. An entry
      # also waits while a field it reads is malformed, so what can change that field's rules changes the
      # entry's answer, and any rule reads an excluded field as absent.
      def dependents_of(node, resolver)
        index = {}
        entries = []
        # The fields whose exclusion a field decides, by that field.
        hides = []
        # The places whose required a mutation writes, and those it writes whole, which can change what an
        # object always requires.
        rewritten = {}
        # Each list of targets is a hash, an ordered set, since a large group reads each of its fields from every other.
        add = lambda do |read, target|
          next if target.empty? || target == read

          (index[read] ||= {})[target] = true
        end
        visit = lambda do |current, at, seen, owner|
          next unless current.is_a?(Hash)

          if owner
            Keywords.read_keywords(current).each { |keyword| Keywords.inputs_of_source(current[keyword]) { |path| add.call(join_dots(owner, path), at) } }
          end
          writes = writes_of(current, resolver)
          listed = lambda do |field, keyword|
            writes.select { |write| write.written.at == field && write.written.rest.first == keyword }.map { |write| write.operation[:value] }
          end
          writes.each do |write|
            fields = changed_fields(write.operation, write.written, listed, resolver)
            # A field written whole is excluded, or not, as what is written says.
            excludes = write.written.rest.empty? || (write.written.part.is_a?(Hash) && write.written.part.key?(:excluded))
            rewritten[join_read(at, write.written.at)] = true if write.written.rest.empty? || write.written.rest.first == "required"
            Engine.inputs_of(write.mutation[:conditions]) do |path|
              fields.each do |field|
                add.call(join_dots(at, path), join_read(at, field))
                hides << [join_dots(at, path), join_read(at, field)] if excludes
              end
            end
            # What it writes reads once the mutation matches, as what the node holds does.
            visit.call(write.written.part, join_read(at, write.written.at), seen, owner_of(at, write.written, owner))
          end
          if current[:issues].is_a?(Array)
            current[:issues].each do |entry|
              next unless entry.is_a?(Hash)

              target = entry[:path].is_a?(String) ? join_dots(at, entry[:path]) : at
              reads = []
              Engine.inputs_of(entry[:conditions]) { |path| reads << join_dots(at, path) }
              entry[:params].each_value { |param| Keywords.inputs_of_source(param) { |path| reads << join_dots(at, path) } } if entry[:params].is_a?(Hash)
              entries << [reads, target]
            end
          end
          # Choosing another variant takes away the fields of the one before.
          variants = Variants.variants_of(current, resolver)
          if variants
            by = join_key(at, variants.key)
            variants.branches.each do |branch|
              branch.node[:properties].each_key do |name|
                add.call(by, join_key(at, name))
                hides << [by, join_key(at, name)] if name.to_s != variants.key
              end
            end
          end
          if current[:dependentRequired].is_a?(Hash)
            current[:dependentRequired].each do |trigger, brings|
              names = []
              names_in(brings, names)
              names.each { |name| add.call(join_key(at, trigger), join_key(at, name)) }
            end
          end
          key = current[:schema]
          visit.call(Engine.reference_of(current, resolver), at, seen + [key], owner) if key.is_a?(String) && !seen.include?(key)
          map_children(current) do |child, name, many|
            visit.call(child, name ? join_key(at, name) : many == "[]" ? "#{at}[]" : many ? join_read(at, many) : at, seen, name || many == "*" ? at : owner)
            child
          end
        end
        visit.call(node, "", [], nil)
        # An optional object left with no values once read is not there, so each field inside one decides whether
        # its own fields are asked for, at every depth.
        holds = lambda do |field|
          target = field.is_a?(Hash) && field[:schema].is_a?(String) ? Engine.reference_of(field, resolver) : field
          target.is_a?(Hash) && (target[:type] == "object" || target[:properties].is_a?(Hash) || target[:oneOf].is_a?(Array))
        end
        child_path = ->(at, name, many) { name ? join_key(at, name) : many == "[]" ? "#{at}[]" : many ? join_read(at, many) : at }
        own_fields = lambda do |current, seen, found = {}|
          next found unless current.is_a?(Hash)

          key = current[:schema]
          next(seen.include?(key) ? found : own_fields.call(Engine.reference_of(current, resolver), seen + [key], found)) if key.is_a?(String)

          current[:properties].each_key { |name| found[name.to_s] = true } if current[:properties].is_a?(Hash)
          # An open object can require a key it does not list.
          current[:required].each { |name| found[name] = true if name.is_a?(String) } if current[:required].is_a?(Array)
          current[:oneOf].each { |branch| own_fields.call(branch, seen, found) } if current[:oneOf].is_a?(Array)
          found
        end
        inside = lambda do |current, at, seen, found|
          next unless current.is_a?(Hash)

          key = current[:schema]
          if key.is_a?(String)
            inside.call(Engine.reference_of(current, resolver), at, seen + [key], found) unless seen.include?(key)
            next
          end
          map_children(current) do |child, name, many|
            path = child_path.call(at, name, many)
            found[path] = true if name || many
            inside.call(child, path, seen, found)
            child
          end
        end
        optionals = lambda do |current, at, seen|
          next unless current.is_a?(Hash)

          key = current[:schema]
          if key.is_a?(String)
            optionals.call(Engine.reference_of(current, resolver), at, seen + [key]) unless seen.include?(key)
            next
          end
          map_children(current) do |child, name, many|
            path = child_path.call(at, name, many)
            # An object the parent always requires is there whatever its fields hold, so they decide nothing about
            # it, unless a mutation can change what the parent requires.
            always = current[:required].is_a?(Array) && current[:required].include?(name.to_s) && !rewritten.key?(at) &&
                     !Derived.takes_null?(child, resolver)
            if name && !always && holds.call(child)
              fields = own_fields.call(child, seen).keys.map { |field| join_key(path, field) }
              found = {}
              inside.call(child, path, seen, found)
              found.each_key { |read| fields.each { |field| add.call(read, field) } }
            end
            optionals.call(child, path, seen)
            child
          end
        end
        optionals.call(node, "", [])
        # Entries judge no shape themselves, so one pass over what the rest can change is enough.
        shaped = index.map { |changed, fields| [changed, fields.keys] }
        entries.each do |reads, target|
          reads.each { |read| add.call(read, target) }
          shaped.each { |changed, fields| add.call(changed, target) if fields.any? { |field| reads.include?(field) } }
        end
        # Rules read an excluded field as absent, so what decides that decides what they answer too, through
        # as many fields as exclude one another in turn.
        size = -> { index.each_value.sum(&:length) }
        before = -1
        until hides.empty? || before == size.call
          before = size.call
          hides.each do |by, field|
            index.to_a.each do |read, fields|
              next unless read == field || read.start_with?("#{field}.") || read.start_with?("#{field}[]")

              fields.keys.each { |target| add.call(by, target) }
            end
          end
        end
        index.transform_values!(&:keys)
      end

      # A path as reads_of writes it, with [] for every index.
      def canonical_read(steps)
        Paths.format_steps(steps.map { |step| step.kind == :index ? Paths::ITEMS : step })
      end

      # A dependent's path for a form library, by the row and the key of the field that changed where the two
      # share a list or an open object, so a row's dependents are that row's: items[].price for items.2.room is
      # items.2.price, and labels.*.note for labels.nl.text is labels.nl.note. What they do not share keeps []
      # and *. read is what the change was found by, as reads_of writes it.
      def place_dependent(dependent, read, changed)
        read_steps = Paths.parse(read)
        shared = true
        placed = Paths.parse(dependent).each_with_index.map do |step, at|
          shared &&= at < changed.length && step == read_steps[at]
          shared ? changed[at] : step
        end
        Paths.format_steps(placed)
      end

      # Whether a value is one of a field's choices now, or the field has none. A list of choices is, while one of
      # its items still is.
      def choice?(field, value, resolver)
        options = Derived.options(field, resolver)
        return true unless options.is_a?(Array) && !options.empty?

        offered = ->(item) { options.any? { |option| Values.same?(option.value, item) } }
        value.is_a?(Array) ? value.any?(&offered) : offered.call(value)
      end

      # The fields required now in a value, by dots with each row's index, with each node's matching
      # mutations applied for the value at it, inside the objects, open keys and rows the value holds, and those
      # of them without a value. A field that is absent is missing, as validation reads it.
      def progress_of(node, value, adjust, resolver, read = nil)
        required = []
        missing = []
        # seen is the schemas followed at this place in the value, which going deeper into it starts again, so a
        # schema that holds itself counts at every depth, as far as validating follows one.
        visit = lambda do |current, at, held, depth = 0, seen = []|
          next if depth > Engine::MAX_REFERENCE_DEPTH

          resolved = adjust.call(current, held)
          followed = seen.dup
          while resolved.is_a?(Hash) && resolved[:schema].is_a?(String)
            key = resolved[:schema]
            break if followed.include?(key)

            followed << key
            resolved = adjust.call(Engine.reference_of(resolved, resolver), held)
          end
          next if resolved.is_a?(Hash) && resolved[:schema].is_a?(String)

          # The variant the value says it is, or the branch that takes it, such as a nullable object's.
          inner = lambda do |each|
            next nil unless each.is_a?(Hash)

            Variants.variant_for(each, held, resolver) || (each[:oneOf].is_a?(Array) ? Engine.sole_branch(each, held, resolver) : nil)
          end
          branch = inner.call(resolved)
          next visit.call(branch, at, held, depth, followed) if branch
          next unless resolved.is_a?(Hash)

          if held.is_a?(Array)
            next unless resolved.key?(:items)

            held.each_with_index { |item, position| visit.call(resolved[:items], join_read(at, position.to_s), item, depth + 1) }
            next
          end
          next unless held.is_a?(Hash)

          properties = Engine.named_fields(resolved[:properties], resolver)
          keys = Engine.required_keys(resolved, held)
          keys.each_key do |name|
            field = properties[name]
            # An object is no field to fill: its own required fields are, below.
            next if (field.is_a?(Hash) && field[:excluded] == true) || Reading.holds_object?(field, resolver)

            path = join_key(at, name)
            required << path
            given = held.fetch(name, ABSENT)
            # The choices it has now, such as those a lookup by another field gives.
            choices = read && field.is_a?(Hash) && !Keywords.read_keywords(field).empty? ? Keywords.describe_node(field, read, held) : field
            missing << path if given.equal?(ABSENT) || (given.is_a?(Array) && given.empty?) || !choice?(choices, given, resolver)
          end
          # In name order, which every SDK can follow whatever its maps keep. A required object nothing was
          # entered for counts what it asks for.
          properties.keys.sort.each do |name|
            child = Values.child_of(held, name)
            field = properties[name]
            if !child.equal?(ABSENT)
              visit.call(field, join_key(at, name), child, depth + 1)
            elsif keys.key?(name) && !(field.is_a?(Hash) && field[:excluded] == true) && Reading.holds_object?(field, resolver)
              visit.call(field, join_key(at, name), {}, depth + 1, followed)
            end
          end
          additional = resolved[:additionalProperties]
          next unless additional.is_a?(Hash)

          (held.keys - properties.keys).sort.each { |name| visit.call(additional, join_key(at, name), held[name], depth + 1) }
        end
        visit.call(node, "", value)
        Schemas::Progress.new(required, missing)
      end
    end
  end
end
