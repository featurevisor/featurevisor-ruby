# frozen_string_literal: true

module Featurevisor
  module Schemas
    # Which fields to validate again when one changes, worked out from a schema as written.
    module Views
      # The fields to validate again when another changes, by what that one is read as. reaching holds those
      # whose rules change inside them too, where the others are only asked for or told of. steps holds every
      # path of the two as steps.
      Dependents = Struct.new(:index, :reaching, :steps)

      module_function

      # A node with the shapes of its oneOf as an operation that writes some leaves them.
      def reshaped_by(operation, written, resolver)
        node = Engine.follow_node(written.before, resolver)
        shapes = Engine.child(node, :oneOf)
        rest = written.rest
        # The whole list, one shape in the place of another, or one beside the others.
        others = (shapes.is_a?(Array) ? shapes : []).reject.with_index do |_shape, at|
          operation[:op] == "set" && !(rest.length > 1 && at != rest[1])
        end
        value = operation[:value]
        (node || {}).merge(oneOf: others + (value.is_a?(Array) ? value : [value]))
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

      # Whether a path as reads_of writes it leads inside what another does.
      def inside?(path, around)
        path.length > around.length && (path[around.length] == "." || path[around.length] == "[") && path.start_with?(around)
      end

      # Every path a path leads inside, as inside? has it.
      def paths_around(path)
        found = []
        path.each_char.with_index { |character, at| found << path[0, at] if character == "." || character == "[" }
        found
      end

      # Whether a field's rules can take an object, so it can be there with nothing in it.
      def can_hold_object?(field, resolver)
        target = field.is_a?(Hash) && field[:schema].is_a?(String) ? Engine.reference_of(field, resolver) : field
        target.is_a?(Hash) && (target[:type] == "object" || target[:properties].is_a?(Hash) || target[:oneOf].is_a?(Array))
      end

      # Collects the names of an object's own fields, its variants' too, and of those it requires, since an open
      # object can require a key it does not list.
      def collect_own_fields(node, resolver, listed, required, seen)
        return unless node.is_a?(Hash)

        key = node[:schema]
        if key.is_a?(String)
          collect_own_fields(Engine.reference_of(node, resolver), resolver, listed, required, seen + [key]) unless seen.include?(key)
          return
        end
        node[:properties].each_key { |name| listed[name.to_s] = true } if node[:properties].is_a?(Hash)
        node[:required].each { |name| required[name] = true if name.is_a?(String) } if node[:required].is_a?(Array)
        node[:oneOf].each { |branch| collect_own_fields(branch, resolver, listed, required, seen) } if node[:oneOf].is_a?(Array)
      end

      # The path of a node's child, as map_children names it: a key, its items or its values, or a branch at its own.
      def child_path(at, name, many)
        return join_key(at, name) if name
        return "#{at}[]" if many == "[]"

        many ? join_read(at, many) : at
      end

      # Collects the path of everything inside a node at a place, at every depth.
      def collect_paths_inside(node, at, resolver, found, seen = [])
        return unless node.is_a?(Hash)

        key = node[:schema]
        if key.is_a?(String)
          collect_paths_inside(Engine.reference_of(node, resolver), at, resolver, found, seen + [key]) unless seen.include?(key)
          return
        end
        map_children(node) do |child, name, many|
          path = child_path(at, name, many)
          found[path] = true if name || many
          collect_paths_inside(child, path, resolver, found, seen)
          child
        end
      end

      # Which fields, relative to a node, to validate again when another changes: for each field the
      # conditions of a mutation or an issue entry read, at any depth and through references, the fields that
      # mutation changes and the field that entry reports at, whether its conditions match now or not, as
      # reads_of writes paths. An entry's params read too, since its message words what they read. An entry
      # also waits while a field it reads, or its own, is malformed, so what can change the rules there changes
      # the entry's answer, and any rule reads an excluded field as absent.
      def dependents_of(node, resolver)
        index = {}
        reaching = {}
        entries = []
        # The fields a field excludes or asks for, by that field, and whether it excludes them.
        decides = {}
        # The places that hold an object, which is there once it is asked for, even with no value in it, and the
        # fields it then requires.
        objects = {}
        # The places whose required a mutation writes, and those it writes whole, which can change what an
        # object always requires.
        rewritten = {}
        # The fields mutations require in an object, by the object's place.
        brought = {}
        # What mutations write, by its place, and the fields they write whole, which the schema need not list.
        parts = []
        wholes = []
        # The field that tells an object's variants apart, by the object's place.
        telling = {}
        # Each list of targets is a hash, an ordered set, since a large group reads each of its fields from every other.
        add = lambda do |read, target, reaches = false|
          next if target.empty? || target == read

          (index[read] ||= {})[target] = true
          (reaching[read] ||= {})[target] = true if reaches
        end
        # A field told of what is inside it is a dependent of itself, so a change inside finds it.
        add_self = ->(target) { (index[target] ||= {})[target] = true unless target.empty? }
        reaches = ->(read, target) { reaching[read]&.key?(target) || false }
        # Choosing another variant takes away the fields of the one before.
        takes_away = lambda do |by, gone|
          add.call(by, gone, true)
          decides[[by, gone, true]] = true
        end
        choose = lambda do |current, at|
          variants = Variants.variants_of(current, resolver)
          # Items that repeat, and a value that fits no shape or several, are told at the list and the choice.
          add_self.call(at) if current[:uniqueItems] == true || (!variants && !Derived.non_null_branch(current, resolver))
          next unless variants

          by = telling[at] = join_key(at, variants.key)
          variants.branches.each do |branch|
            branch.node[:properties].each_key { |name| takes_away.call(by, join_key(at, name)) }
          end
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
            written = write.written
            part = written.part
            rest = written.rest
            place = join_read(at, written.at)
            fields = changed_fields(write.operation, written, listed, resolver)
            # A field written whole, or in another variant, is excluded, or not, as what is written says.
            excludes = rest.empty? || rest.first == "oneOf" || some_node(part, resolver, ->(each) { each.key?(:excluded) })
            required = rest.first == "required"
            rewritten[place] = true if rest.empty? || required
            parts << [place, part]
            wholes << [place, join_read(at, written.owner), written.in_branch] if rest.empty? && written.owner
            names_in(Engine.child(part, :required), brought[place] ||= [])
            inside_too = !LISTS_FIELDS.include?(rest.first)
            Engine.inputs_of(write.mutation[:conditions]) do |path|
              by = join_dots(at, path)
              fields.each do |field|
                target = join_read(at, field)
                add.call(by, target, inside_too)
                decides[[by, target, excludes]] = true if excludes || required
              end
            end
            # What it writes reads once the mutation matches, as what the node holds does.
            visit.call(part, place, seen, owner_of(at, written, owner))
            choose.call(reshaped_by(write.operation, written, resolver), place) if rest.first == "oneOf" && write.operation[:op] != "remove"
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
          choose.call(current, at)
          if current[:dependentRequired].is_a?(Hash)
            current[:dependentRequired].each do |trigger, brings|
              names = []
              names_in(brings, names)
              by = join_key(at, trigger)
              names.each do |name|
                add.call(by, join_key(at, name))
                decides[[by, join_key(at, name), false]] = true
              end
            end
          end
          key = current[:schema]
          visit.call(Engine.reference_of(current, resolver), at, seen + [key], owner) if key.is_a?(String) && !seen.include?(key)
          map_children(current) do |child, name, many|
            visit.call(child, child_path(at, name, many), seen, name || many == "*" ? at : owner)
            child
          end
        end
        visit.call(node, "", [], nil)
        wholes.each do |at, owner, in_branch|
          by = in_branch && telling[owner]
          takes_away.call(by, at) if by
        end
        added = wholes.to_h { |at, _owner, _in_branch| [at, true] }
        parts.each { |at, part| collect_paths_inside(part, at, resolver, added) }
        # An optional object left with no values once read is not there, so each field inside one decides whether
        # its own fields are asked for, at every depth, the fields mutations add too. One its parent always
        # requires is there whatever its fields hold, so they decide nothing.
        optional = lambda do |child, path, always, seen|
          next unless can_hold_object?(child, resolver)

          listed = {}
          required = (brought[path] || []).to_h { |name| [name, true] }
          collect_own_fields(child, resolver, listed, required, seen)
          # Two variants can each hold a group of one name.
          (objects[path] ||= []).concat(required.keys.map { |name| join_key(path, name) })
          next if always

          required.each_key { |name| listed[name] = true }
          fields = listed.keys.map { |name| join_key(path, name) }
          found = {}
          collect_paths_inside(child, path, resolver, found, seen)
          added.each_key { |field| found[field] = true if inside?(field, path) }
          found.each_key { |read| fields.each { |field| add.call(read, field) } }
        end
        optionals = lambda do |current, at, seen|
          next unless current.is_a?(Hash)

          key = current[:schema]
          if key.is_a?(String)
            optionals.call(Engine.reference_of(current, resolver), at, seen + [key]) unless seen.include?(key)
            next
          end
          map_children(current) do |child, name, many|
            path = child_path(at, name, many)
            # Items, open values and branches are never left out for being empty, and a mutation can change
            # what the parent requires.
            always = !name || (current[:required].is_a?(Array) && current[:required].include?(name) && !rewritten.key?(at) &&
                               !Derived.takes_null?(child, resolver))
            optional.call(child, path, always, seen)
            optionals.call(child, path, seen)
            child
          end
        end
        optionals.call(node, "", [])
        parts.each do |at, part|
          optional.call(part, at, false, []) if added.key?(at)
          optionals.call(part, at, [])
        end
        decides.each_key do |by, field, excludes|
          objects[field]&.each { |required| add.call(by, required) } unless excludes
        end
        # Entries judge no shape themselves, so one pass over what the rest can change is enough.
        shaped = index.to_a
        entries.each do |reads, target|
          reads.each { |read| add.call(read, target) }
          add_self.call(target)
          waits_for = [*reads, target]
          shaped.each do |changed, fields|
            waited = fields.each_key.any? do |field|
              waits_for.any? do |each|
                field == each || inside?(field, each) || (inside?(each, field) && reaches.call(changed, field))
              end
            end
            add.call(changed, target) if waited
          end
        end
        follow_decisions(index, decides, objects) { |by, read, target| add.call(by, target, reaches.call(read, target)) }
        index.transform_values!(&:keys)
        reaching.transform_values!(&:keys)
        # Every path of the index is parsed here, once, for the lookups of every call.
        steps = {}
        index.each do |read, targets|
          [read, *targets].each { |path| steps[path] ||= Paths.parse(path).freeze }
        end
        Dependents.new(index, reaching, steps)
      end

      # Rules read an excluded field as absent, which changes what holds it too, and an empty object as there
      # only once it is asked for. So what decides either decides what they answer too, through as many fields
      # as decide about one another in turn. Yields what each field then decides, with the read it follows from.
      def follow_decisions(index, decides, objects)
        # Every read, with its place in order, and those inside each path.
        known = [*index.keys, *decides.each_key.map(&:first)].uniq.each_with_index.to_h
        within = {}
        known.each_key do |read|
          paths_around(read).each { |around| (within[around] ||= []) << read }
        end
        leads = {}
        decides.each_key do |by, field, excludes|
          found = known.key?(field) && (excludes || objects.key?(field)) ? [field] : []
          if excludes
            found.concat(within[field]) if within.key?(field)
            paths_around(field).each { |around| found << around if known.key?(around) }
            found.sort_by! { |read| known[read] }
          end
          found.each { |read| (leads[by] ||= {})[read] = true }
        end
        # What each field names before any of this is added, since a walk reaches every step itself.
        own = index.transform_values(&:keys)
        leads.each_key do |by|
          # A list beside the set, which grows while it is walked.
          walked = [by]
          seen = { by => true }
          walked.each do |read|
            leads[read]&.each_key do |following|
              next if seen.key?(following)

              seen[following] = true
              walked << following
            end
          end
          walked.each { |read| own[read]&.each { |target| yield by, read, target } }
        end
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
        shared = true
        dependent.each_with_index.map do |step, at|
          shared &&= at < changed.length && step == read[at]
          shared ? changed[at] : step
        end
      end
    end
  end
end
