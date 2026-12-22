# frozen_string_literal: true

require "delegate"
require "json"

module Featurevisor
  module Schemas
    # Compiles schema nodes, as the datafile holds them, into validators: the port of the JavaScript package's engine.
    module Engine
      # One validation: where issues go and how they are worded.
      class Run
        attr_reader :schema, :sources, :issues, :match, :read, :matches
        attr_accessor :translate, :failed, :trial, :depth, :reading, :entries_above
        # What each branch of a oneOf tried said of an object or a list: whether it failed, and the value as it
        # read it, beside what the answer is named by, which keeps those objects and so their identities.
        attr_accessor :trials
        # With it, a validation only notes where an issue entry reports, without wording anything.
        attr_accessor :entries
        attr_writer :following

        # match answers conditions in the schema's package evaluation, with the context its modules leave,
        # and read what a keyword or an entry's param names, in the same evaluation.
        def initialize(schema, sources, translate, match, read = nil, trial: false, depth: 0, reading: nil, matches: nil)
          @schema = schema
          @sources = sources
          @translate = translate
          @match = match
          @read = read
          @issues = []
          @trial = trial
          @failed = false
          @shapes = nil
          # How many references the walk follows at this point, which only a value nested as deep can need.
          @depth = depth
          # How the value is read, for a schema that does not read every value as given.
          @reading = reading
          # Which mutations matched a value at a node, asked once whoever asks: reading a value and judging it.
          @matches = matches || []
          # Reports only the issue entries of the objects above this depth, for a field of a view, which judges the
          # entries around it on the whole input and its own below it.
          @entries_above = nil
          @trials = nil
          @entries = nil
        end

        # The paths of the issues of shape found so far, which hold back the issues entries that read them.
        def shapes
          @shapes ||= []
        end

        # The references being followed, each as its key and the depth in the value it was met at.
        def following
          @following ||= []
        end

        # A run that only notes whether a branch fails, without wording anything.
        def trial_run
          trial = Run.new(schema, sources, translate, match, read, trial: true, depth: depth, reading: reading, matches: @matches)
          trial.following = @following
          trial.trials = (@trials ||= {})
          trial
        end
      end

      # Where validation is in a value: its path, the message path and schema messages around it with the
      # title and an entry's own message, and around, the object the field sits in, whose fields a lookup's
      # key can read. A value that passes reports nothing, so a place below another keeps its parent and its
      # own key, and builds the paths the first time they are read.
      class Position
        attr_reader :scopes, :title, :own, :around, :level, :mlevel, :list_title

        # A place with its paths given, such as the root, or one an issue is reported at.
        def initialize(path, lookup, around = nil, parent = nil, key = nil, mkey = nil)
          @around = around
          if parent
            @parent = parent
            @key = key
            @mkey = mkey
            @scopes = parent.scopes
            @title = nil
            @own = nil
            @list_title = nil
            @level = parent.level + 1
            @mlevel = mkey.nil? ? parent.mlevel : parent.mlevel + 1
          else
            @path = path
            @mpath = lookup.mpath
            @scopes = lookup.scopes
            @title = lookup.title
            @own = lookup.own
            @list_title = lookup.list_title
            @value_key = lookup.value_key
            @level = path.length
            @mlevel = @mpath.length
          end
        end

        # The place of a key, an index, [] or * below another. mkey is its name in a message path, or nil for
        # a key the schema has no field for, which words its issues as its object does.
        def self.below(parent, key, mkey, around)
          new(nil, nil, around, parent, key, mkey)
        end

        def path
          @path ||= @parent.path + [@key]
        end

        def mpath
          @mpath ||= @mkey.nil? ? @parent.mpath : @parent.mpath + [@mkey]
        end

        # What it says of the messages and the title, which is itself.
        def lookup
          self
        end

        # The same place, moved to the next key of the object or the next index of the list it walks, so a walk
        # makes one place for all of them. Nothing keeps a place after the walk below it returns: an issue takes
        # its path and its words as it is reported.
        def move(key, mkey)
          @key = key
          @mkey = mkey
          @path = nil
          @mpath = nil
          @mlevel = mkey.nil? ? @parent.mlevel : @parent.mlevel + 1
          self
        end

        # For a value of an open object, its key, which every issue about the value carries in its params.
        def value_key
          @parent ? (@mkey == "*" ? @key.to_s : nil) : @value_key
        end

        # For a list's item without a title of its own, the list's, which its issues carry instead.
        def list_titled(title)
          @list_title = title
          self
        end

        # Another set of messages and another title for the place, which its node puts back when it is done.
        def word(scopes, title)
          @scopes = scopes
          @title = title
        end
      end

      # The edition of the schemas it was worked out in, and the branch that takes each kind of value when no two take
      # the same.
      OneOfKinds = Struct.new(:edition, :by_kind)

      # The most references a validation follows inside one another, which limits how deep a value can
      # nest through them: a tree whose nodes each reference the tree's schema can be 128 levels deep. A loop
      # of references at one value, which lint rejects, reaches the limit too. Past it, the walk fails closed.
      MAX_REFERENCE_DEPTH = 128

      # Issues after which an object's issues could not trust the values they compare, format among them,
      # since the operators that read timestamps and versions cannot compare a value that is neither.
      SHAPE_CODES = %w[type required enum const additionalProperties oneOf schemaNotFound format].freeze
      TYPES = %w[string integer number boolean array object].freeze
      NOTHING = ->(_value, _run, _at) {}
      ABSENT = Values::ABSENT
      # Where a reference keeps what mutations of the nodes around it change for this use of the schema.
      OVERRIDES = :"\u0000overrides"
      # Where a node of a view keeps the schemas whose references it stands in the place of.
      INLINED = :"\u0000inlined"
      # What sits beside a reference and belongs to the use, so a path to it stays there.
      BESIDE_REFERENCE = %w[schema messages annotations excluded].freeze
      # Stands for a branch of a oneOf in a rule's path, since a value says which one it is, and a path does not.
      ANY_BRANCH = -1

      # The keys a delivered node may hold in this release: the keywords this package reads, and what sits
      # beside them. Datafiles carry no authoring keys, so any other key is a keyword from a newer release.
      KNOWN_KEYS = %i[type schema oneOf format enum const minimum maximum exclusiveMinimum exclusiveMaximum multipleOf
                      minLength maxLength pattern items minItems maxItems uniqueItems properties required
                      dependentRequired additionalProperties excluded blank trim messages annotations mutations
                      issues hash].push(OVERRIDES, INLINED).freeze
      KNOWN = KNOWN_KEYS.to_h { |key| [key, true] }.freeze
      # The keywords that hold a list, so anything else in one is from a newer release, such as a read.
      LIST_KEYWORDS = %i[required oneOf mutations issues].freeze
      # The values each keyword that says how a field is read can hold.
      READING_KEYWORDS = { excluded: [true, false], trim: [true, false], blank: %w[absent value] }.freeze

      module_function

      def lookup(mpath, scopes, title = nil, own = nil, list_title = nil, value_key = nil)
        Messages::Lookup.new(mpath, scopes, title, own, list_title, value_key)
      end

      EMPTY_FIELDS = {}.freeze

      # An object's properties by their names as text, the keys of the values validated.
      def named_fields(properties, resolver)
        return EMPTY_FIELDS unless properties.is_a?(Hash)

        resolver.kept(properties, :named) { properties.to_h { |key, field| [-key.to_s, field] }.freeze }
      end

      # The value of a key in a schema node, or nil for anything that is no node.
      def child(node, key)
        node.is_a?(Hash) ? node[key] : nil
      end

      # The index of the first item that repeats an earlier one, or nil, in one pass.
      def repeated_at(list)
        seen = {}
        list.each_with_index do |item, index|
          text = Values.text_of(item)
          return index if seen.key?(text)

          seen[text] = true
        end
        nil
      end

      # Reports an issue at a position, worded by the messages around it. An own message, a check's, wins over every other.
      def report(run, at, code, params, own = nil)
        path = at.path
        found = at.lookup
        run.failed = true
        run.shapes << path if SHAPE_CODES.include?(code)
        return if run.trial

        if run.entries
          run.entries.add(path) if code == "refine"
          return
        end
        # The field's title, so a message can say {title} is required.
        title = found.title || found.list_title
        params = params.merge(title: title) unless title.nil?
        # An open object's value's key, so a message can name which, never over a key of the issue's own.
        value_key = at.value_key
        params = { key: value_key }.merge(params) if value_key && !params.key?(:key)
        message = Messages.choose(code, params, path, found, run.sources, own)
        # Frozen through, since modules that see the validation share it: its keys are the
        # value's own, frozen as hash keys are, or the schema's, frozen when it compiles.
        run.issues << Issue.new(message, path.dup.freeze, code, params.freeze, run.schema, nil)
      end

      # Hands each issue from an index on to the instance's translate, the last step of its wording,
      # once mutations have named theirs, so a translator sees the mutation too.
      def translate(run, from = 0)
        return unless run.translate

        (from...run.issues.length).each do |index|
          issue = run.issues[index]
          translated = run.translate.call(issue, run.sources.info)
          run.issues[index] = issue.with(message: translated) if translated.is_a?(String)
        end
      end

      # Where a missing field's issue sits: at the field, worded by the messages for that field, with its title.
      def missing_field(path, mpath, scopes, field, resolver)
        scopes = own_scopes(field, mpath.length, resolver, scopes.dup)
        Position.new(path, lookup(mpath, scopes, title_of(field, resolver)))
      end

      # The schema a reference leads to, as this use of it has it: after the schema's own mutations come the
      # changes that mutations around the reference make, so the use has the last word, and every other use stays as it is.
      def reference_of(node, resolver)
        target = resolver.node(node[:schema])
        overrides = node[OVERRIDES]
        return target unless target && overrides.is_a?(Array)

        use = resolver.kept(node, :use) { [target, target.merge(mutations: (target[:mutations] || []) + overrides)] }
        # The reference leads to another schema now, in a later datafile.
        use = resolver.keep(node, :use, [target, target.merge(mutations: (target[:mutations] || []) + overrides)]) unless use.first.equal?(target)
        use.last
      end

      # How much of an operation's path leads to a reference that the rest goes on past, or nil.
      def past_reference(rules, path)
        return nil unless path.is_a?(Array)

        node = rules
        index = 0
        while index < path.length
          part = path[index]
          return path[0...index] if node.is_a?(Hash) && node[:schema].is_a?(String) && !BESIDE_REFERENCE.include?(part)

          case part
          when "properties"
            name = path[index + 1]
            properties = child(node, :properties)
            node = name.is_a?(String) && properties.is_a?(Hash) ? properties[name.to_sym] : nil
            index += 2
          when "items", "additionalProperties"
            node = child(node, part.to_sym)
            index += 1
          when "oneOf"
            branches = child(node, :oneOf)
            position = path[index + 1]
            node = branches.is_a?(Array) && position.is_a?(Integer) ? branches[position] : nil
            index += 2
          else return nil
          end
        end
        nil
      end

      # A node's annotations, over those of the schema it references, so the reference's own win.
      def annotations_of(node, resolver, seen = [])
        return nil unless node.is_a?(Hash)

        own = node[:annotations].is_a?(Hash) ? node[:annotations] : nil
        key = node[:schema]
        return own unless key.is_a?(String) && !seen.include?(key)

        referenced = annotations_of(reference_of(node, resolver), resolver, seen + [key])
        return referenced.merge(own) if referenced && own

        own || referenced
      end

      # A node's title annotation, through the schema it references.
      def title_of(node, resolver)
        own_title(annotations_of(node, resolver))
      end

      # A title, which text that is empty or all white space is not.
      def own_title(annotations)
        title = annotations.is_a?(Hash) ? annotations[:title] : nil
        title.is_a?(String) && !Values.blank_text?(title) ? title : nil
      end

      # What an enum's options annotation says about one value, keyed by the value, or its JSON text.
      def option_entry(node, value)
        options = node.dig(:annotations, :options)
        return nil unless options.is_a?(Hash)

        entry = options[(value.is_a?(String) ? value : Values.stringify(value)).to_sym]
        entry.is_a?(Hash) ? entry : nil
      end

      def put_titles(params, entries)
        titles = entries.map { |entry| entry.is_a?(Hash) ? entry[:title] : nil }
        params[:titles] = titles if !titles.empty? && titles.all? { |title| title.is_a?(String) }
      end

      # Schema messages around a field: its own node's, and a referenced schema's root's.
      def own_scopes(node, base, resolver, scopes, seen = [])
        return scopes unless node.is_a?(Hash)

        scopes << Messages::Scope.new(node[:messages], base) if node[:messages].is_a?(Hash)
        key = node[:schema]
        if key.is_a?(String) && !seen.include?(key)
          own_scopes(reference_of(node, resolver), base, resolver, scopes, seen + [key])
        end
        scopes
      end

      # What a node says of a value: the node a reference leads to, and for one with variants, its shared
      # fields with those of the variant the value says it is. Without a value, the shared fields alone.
      def resolve_node(node, resolver, value = ABSENT)
        resolved = follow_node(node, resolver)
        # Only a node with a oneOf can have variants.
        return resolved unless resolved.is_a?(Hash) && resolved[:oneOf].is_a?(Array)

        # A variant can have variants of its own, though never more than a value can nest.
        MAX_REFERENCE_DEPTH.times do
          variant = resolved && Variants.variant_for(resolved, value, resolver)
          break unless variant

          resolved = variant
        end
        resolved
      end

      # The node a reference leads to, through any chain of references.
      def follow_node(node, resolver)
        # The references followed, kept only for a node that is one.
        seen = nil
        current = node
        # A node is a hash from JSON, and most hold no reference, so the common case asks nothing more.
        while current.is_a?(Hash)
          key = current[:schema]
          return current if key.nil? || !key.is_a?(String)
          return nil if seen&.include?(key)

          (seen ||= []) << key
          current = reference_of(current, resolver)
        end
        nil
      end

      def branch_kinds(resolved)
        return nil if resolved.nil? || resolved[:oneOf].is_a?(Array)

        type = resolved[:type]
        return [type == "integer" ? "number" : type.to_s] if type && type != ""
        return [Values.kind_of(resolved[:const])] if resolved.key?(:const)
        return resolved[:enum].map { |option| Values.kind_of(option) }.uniq if resolved[:enum].is_a?(Array)

        nil
      end

      # Whether a node is a oneOf whose every branch is a const, a list of choices like an enum.
      def const_list?(node, resolver)
        branches = node[:oneOf]
        branches.is_a?(Array) && !branches.empty? && branches.all? { |branch| resolve_node(branch, resolver)&.key?(:const) }
      end

      # The one branch of a oneOf that takes a value's kind, or nil when several do, none does, or a branch
      # cannot say what it takes.
      def sole_branch(node, value, resolver)
        kind = Values.kind_of(value)
        sole = nil
        node[:oneOf].each do |branch|
          kinds = branch_kinds(resolve_node(branch, resolver))
          return nil unless kinds
          next unless kinds.include?(kind)
          return nil if sole

          sole = branch
        end
        sole
      end

      def compile_const_list(node, resolver)
        branches = node[:oneOf]
        lambda do |value, run, at|
          options = branches.map { |branch| resolve_node(branch, resolver)&.[](:const) }
          next if options.any? { |option| Values.same?(value, option) }

          params = { options: Values.frozen_copy(options) }
          put_titles(params, branches.map { |branch| annotations_of(branch, resolver) })
          report(run, at, "enum", params)
        end
      end

      def compile_one_of(node, resolver)
        references = node[:oneOf].any? { |branch| branch.is_a?(Hash) && branch[:schema].is_a?(String) }
        return compile_const_list(node, resolver) if !references && const_list?(node, resolver)

        general = compile_one_of_branches(node, resolver)
        return general unless references

        # What a referenced schema says can change with a datafile that leaves this node as it is, so
        # whether the branches are a list of constants is decided at each call, and not kept with the node.
        list = compile_const_list(node, resolver)
        ->(value, run, at) { (const_list?(node, resolver) ? list : general).call(value, run, at) }
      end

      def compile_one_of_branches(node, resolver)
        branch_nodes = node[:oneOf]
        branches = branch_nodes.map { |branch| resolver.compile(branch) }
        cached = nil
        # What the branches take, kept while no schema changes, since a branch, or what it holds, can reference any.
        kinds_now = lambda do
          current = cached
          edition = resolver.edition
          next current if current && current.edition == edition

          nodes = branch_nodes.map { |branch| resolve_node(branch, resolver) }
          # Disjoint when every branch can say what it takes and no kind repeats across them.
          by_kind = {}
          disjoint = true
          nodes.each_with_index do |resolved, index|
            kinds = branch_kinds(resolved)
            if kinds.nil?
              disjoint = false
            else
              kinds.each { |kind| by_kind.key?(kind) ? (disjoint = false) : (by_kind[kind] = index) }
            end
            break unless disjoint
          end
          cached = OneOfKinds.new(edition, disjoint ? by_kind : nil)
        end
        lambda do |value, run, at|
          # Objects told apart by a field: the one the value names judges it, with the shared fields.
          variant = Variants.variant_for(node, value, resolver)
          if variant
            resolver.compile(variant).call(value, run, at)
            next
          end

          by_kind = kinds_now.call.by_kind
          if by_kind
            # The value's type selects a branch, whose own issues are the ones reported.
            selected = by_kind[Values.kind_of(value)]
            if selected
              branches[selected].call(value, run, at)
            else
              report(run, at, "oneOf", { matches: 0 })
            end
            next
          end
          matches = 0
          taken = nil
          reading = run.reading
          # Branches that lead to the same schema again, as a filter's or a tree's do, would try what is inside
          # the value once for each branch around it, twice as often with every level. So a branch tries an
          # object or a list once, and answers the same from then on. Only a oneOf inside a branch can be asked
          # again, so the outermost remembers nothing.
          where = run.trial && (value.is_a?(Hash) || value.is_a?(Array)) ? tried_at(value, run, at) : nil
          branches.each_with_index do |branch, index|
            branch_node = branch_nodes[index]
            if where
              # What is beside the value counts only where the branch can read it.
              around = looks_beside?(branch_node, resolver) ? at.around : nil
              named = [branch_node.object_id, around.object_id, *where]
              if (kept = run.trials[named])
                unless kept[0]
                  matches += 1
                  taken = [branch_node, kept[1]]
                end
                next
              end
            end
            trial = run.trial_run
            # Each branch can exclude, trim or leave blank other fields than the next.
            read = reading ? reading.read(branch_node, value) : value
            branch.call(read, trial, at)
            run.trials[named] = [trial.failed, read, value, around, branch_node] if where
            next if trial.failed

            matches += 1
            taken = [branch_node, read]
          end
          if matches != 1
            report(run, at, "oneOf", { matches: matches })
          elsif reading
            reading.took(node, value, taken[0], taken[1])
          end
        end
      end

      # Where a value is tried: itself, how deep it is, how many references led there, and those followed at
      # this very value, which a branch cannot come back to.
      def tried_at(value, run, at)
        following = run.following
        index = following.length - 2
        followed = []
        while index >= 0 && following[index + 1] == at.level
          followed << following[index]
          index -= 2
        end
        [value.object_id, at.level, run.depth, *followed]
      end

      # Whether a branch can read what is beside its value, as a limit looked up by a field there does.
      def looks_beside?(branch, resolver)
        node = resolve_node(branch, resolver)
        # What is beside a list is beside its items too, however many lists are in one another.
        (MAX_REFERENCE_DEPTH + 1).times do |depth|
          return false unless node
          return true if node[:oneOf].is_a?(Array) || !node[:mutations].nil? || !Keywords.read_keywords(node).empty?

          node = resolve_node(node[:items], resolver) if depth < MAX_REFERENCE_DEPTH
        end
        true
      end

      def number_keyword(node, key)
        Values.number?(node[key]) ? node[key] : nil
      end

      def compile_string(node, resolver)
        # What the rules take from the node is worked out once, and again for a copy that holds what it read.
        lengths = ->(rules) { [number_keyword(rules, :minLength), number_keyword(rules, :maxLength)] }
        own_lengths = lengths.call(node)
        format = node[:format]
        source = node[:pattern].is_a?(String) ? node[:pattern] : nil
        pattern = source && Patterns.compile(source)
        lambda do |value, run, at, rules|
          report(run, at, "format", { format: format }) if format && !Formats.matches?(format, value)
          min_length, max_length = rules ? lengths.call(rules) : own_lengths
          if min_length || max_length
            length = value.length
            report(run, at, "minLength", { minLength: min_length, length: length }) if min_length && length < min_length
            report(run, at, "maxLength", { maxLength: max_length, length: length }) if max_length && length > max_length
          end
          if source
            # A pattern Ruby cannot compile fails closed, since no value can be shown to match it.
            resolver.unsupported_pattern(source) if pattern.nil?
            report(run, at, "pattern", { pattern: source }) if pattern.nil? || !Patterns.match?(pattern, value)
          end
        end
      end

      # A node of type string, which checks the kind once and then runs only the keywords it has: a string
      # with none of its own runs nothing after the kind check. Text length is counted in code points only when
      # the bytes cannot settle it, since a length lies between a quarter of the bytes, rounded up, and all of them.
      def typed_string(node, resolver)
        min_length = number_keyword(node, :minLength)
        max_length = number_keyword(node, :maxLength)
        format = node[:format]
        source = node[:pattern].is_a?(String) ? node[:pattern] : nil
        pattern = source && Patterns.compile(source)
        wrong = lambda do |value, run, at|
          report(run, at, "type", { type: "string", received: Values.kind_of(value) })
        end
        if min_length.nil? && max_length.nil? && format.nil? && source.nil?
          return ->(value, run, at) { wrong.call(value, run, at) unless value.is_a?(String) }
        end

        lambda do |value, run, at|
          next wrong.call(value, run, at) unless value.is_a?(String)

          report(run, at, "format", { format: format }) if format && !Formats.matches?(format, value)
          if min_length || max_length
            bytes = value.bytesize
            unless (max_length.nil? || bytes <= max_length) && (min_length.nil? || (bytes + 3) / 4 >= min_length)
              length = value.length
              report(run, at, "minLength", { minLength: min_length, length: length }) if min_length && length < min_length
              report(run, at, "maxLength", { maxLength: max_length, length: length }) if max_length && length > max_length
            end
          end
          if source
            # A pattern Ruby cannot compile fails closed, since no value can be shown to match it.
            resolver.unsupported_pattern(source) if pattern.nil?
            report(run, at, "pattern", { pattern: source }) if pattern.nil? || !Patterns.match?(pattern, value)
          end
        end
      end

      # The keywords a number's rules hold, each only when it is a number, in the order of numbers' names.
      def numbers_of(node)
        %i[minimum maximum exclusiveMinimum exclusiveMaximum multipleOf].map { |name| number_keyword(node, name) }
      end

      def compile_number(node)
        own_numbers = numbers_of(node)
        # Most numbers have a bound or two and nothing else.
        plain = own_numbers[2..].all?(&:nil?)
        lambda do |value, run, at, rules|
          minimum, maximum, above, below, multiple = rules ? numbers_of(rules) : own_numbers
          number = value.to_f
          report(run, at, "minimum", { minimum: minimum, value: value }) if minimum && number < minimum.to_f
          report(run, at, "maximum", { maximum: maximum, value: value }) if maximum && number > maximum.to_f
          next if plain && !rules

          report(run, at, "exclusiveMinimum", { exclusiveMinimum: above, value: value }) if above && number <= above.to_f
          report(run, at, "exclusiveMaximum", { exclusiveMaximum: below, value: value }) if below && number >= below.to_f
          report(run, at, "multipleOf", { multipleOf: multiple, value: value }) if multiple && !(number % multiple.to_f).zero?
        end
      end

      # A node of type integer or number, which checks the kind once, and runs nothing after it without bounds.
      def typed_number(node)
        integer = node[:type] == "integer"
        minimum, maximum, above, below, multiple = numbers_of(node)
        minimum_f = minimum&.to_f
        maximum_f = maximum&.to_f
        above_f = above&.to_f
        below_f = below&.to_f
        multiple_f = multiple&.to_f
        bare = minimum.nil? && maximum.nil? && above.nil? && below.nil? && multiple.nil?
        plain = above.nil? && below.nil? && multiple.nil?
        type = node[:type]
        lambda do |value, run, at|
          number = nil
          if value.is_a?(Integer)
            converted = value.to_f
            number = converted if converted.finite?
          elsif value.is_a?(Float)
            number = value if value.finite? && (!integer || value == value.floor)
          end
          next report(run, at, "type", { type: type, received: Values.kind_of(value) }) if number.nil?
          next if bare

          report(run, at, "minimum", { minimum: minimum, value: value }) if minimum && number < minimum_f
          report(run, at, "maximum", { maximum: maximum, value: value }) if maximum && number > maximum_f
          next if plain

          report(run, at, "exclusiveMinimum", { exclusiveMinimum: above, value: value }) if above && number <= above_f
          report(run, at, "exclusiveMaximum", { exclusiveMaximum: below, value: value }) if below && number >= below_f
          report(run, at, "multipleOf", { multipleOf: multiple, value: value }) if multiple && !(number % multiple_f).zero?
        end
      end

      # An array's rules. checked adds the kind check, for a node whose type is array, so it is made once.
      def compile_array(node, resolver, checked = false)
        counts = ->(rules) { [number_keyword(rules, :minItems), number_keyword(rules, :maxItems)] }
        own_counts = counts.call(node)
        items = node.key?(:items) ? resolver.compile(node[:items]) : nil
        unique = node[:uniqueItems] == true
        lambda do |value, run, at, rules = nil|
          if checked && !value.is_a?(Array)
            next report(run, at, "type", { type: node[:type], received: Values.kind_of(value) })
          end

          min_items, max_items = rules ? counts.call(rules) : own_counts
          report(run, at, "minItems", { minItems: min_items, count: value.length }) if min_items && value.length < min_items
          report(run, at, "maxItems", { maxItems: max_items, count: value.length }) if max_items && value.length > max_items
          if unique
            repeated = repeated_at(value)
            report(run, at, "uniqueItems", { index: repeated }) if repeated
          end
          next if value.empty?

          # One place for every item, moved from one to the next.
          # An item without a title of its own is about the list, so it takes the list's.
          position = Position.below(at, 0, "[]", at.around).list_titled(at.title || at.list_title)
          value.each_with_index do |item, index|
            position.move(index, "[]")
            if items
              items.call(item, run, position)
            elsif !item.is_a?(String)
              # An array without items holds strings only.
              report(run, position, "type", { type: "string", received: Values.kind_of(item) })
            end
          end
        end
      end

      # The keys an object requires for a value, in order, each with the key that asks for it, or nil for one
      # required lists: those, then for each key of dependentRequired the value has, the ones it brings.
      # Each comes once.
      def required_keys(node, value)
        keys = {}
        node[:required].each { |key| keys[key] = nil if key.is_a?(String) } if node[:required].is_a?(Array)
        dependent = node[:dependentRequired]
        if dependent.is_a?(Hash)
          # In name order, so a key two others bring names the same one in every SDK.
          dependent.map { |trigger, brings| [-trigger.to_s, brings] }.sort_by(&:first).each do |trigger, brings|
            next if !brings.is_a?(Array) || Values.child_of(value, trigger).equal?(ABSENT)

            brings.each { |key| keys[key] = trigger if key.is_a?(String) && !keys.key?(key) }
          end
        end
        keys
      end

      # The params of a missing key's issue, naming the key that asks for it when another does.
      def missing_params(key, depended)
        depended.nil? ? { key: key } : { key: key, dependentOn: depended }
      end

      # An object's rules. checked adds the kind check, for a node whose type is object, so it is made once.
      def compile_object(node, resolver, checked = false)
        properties = node[:properties].is_a?(Hash) ? node[:properties] : nil
        # Fields by their names as strings, the keys of the values validated.
        fields = (properties || {}).to_h { |key, property| [key.to_s, property] }
        compiled = fields.transform_values { |property| resolver.compile(property) }
        # Without dependentRequired, what an object requires is the same for every value, less what does not apply.
        required = if node[:dependentRequired].is_a?(Hash)
                     nil
                   else
                     required_keys(node, {}).keys.map { |key| -key }
                                            .reject { |key| fields[key].is_a?(Hash) && fields[key][:excluded] == true }.freeze
                   end
        has_additional = node.key?(:additionalProperties)
        additional = node[:additionalProperties]
        compiled_additional = additional.is_a?(Hash) ? resolver.compile(additional) : nil
        # Anything but true or a schema, false included, takes no key beyond properties.
        closed = additional != true && compiled_additional.nil? && (properties || has_additional)
        missing_key = lambda do |run, at, key, trigger|
          field = fields[key]
          # What does not apply is never asked for.
          next if field.is_a?(Hash) && field[:excluded] == true

          missing = missing_field(at.path + [key], at.lookup.mpath + [key], at.lookup.scopes, field, resolver)
          report(run, missing, "required", missing_params(key, trigger))
        end
        lambda do |value, run, at, _rules = nil|
          if checked && !value.is_a?(Hash)
            next report(run, at, "type", { type: node[:type], received: Values.kind_of(value) })
          end

          # Each key required lists must be there, whatever properties holds.
          if required
            required.each { |key| missing_key.call(run, at, key, nil) unless value.key?(key) }
          else
            required_keys(node, value).each { |key, trigger| missing_key.call(run, at, key, trigger) unless value.key?(key) }
          end
          next if value.empty?

          # One place for every field, moved from one to the next.
          position = nil
          value.each do |key, child|
            validate = compiled[key]
            if validate
              position ||= Position.below(at, key, key, value)
              validate.call(child, run, position.move(key, key))
            elsif additional == true
              next
            elsif compiled_additional
              position ||= Position.below(at, key, "*", value)
              compiled_additional.call(child, run, position.move(key, "*"))
            elsif closed
              # An extra key has no field of its own, so the object that rejects it words its issue, without a title.
              report(run, untitled(at, key), "additionalProperties", { key: key })
            elsif !Values.primitive?(child)
              # Without properties or additionalProperties, an object is flat.
              report(run, untitled(at, key), "type", { type: "primitive", received: Values.kind_of(child) })
            end
          end
        end
      end

      # Where a key an object has no field for sits, worded by the object's messages, without a title of its own.
      def untitled(at, key)
        Position.below(at, key, nil, nil)
      end

      def type_matches?(type, value)
        case type
        when "string" then value.is_a?(String)
        when "integer" then Values.integer?(value)
        when "number" then Values.finite_number?(value)
        when "boolean" then Values.boolean?(value)
        when "array" then value.is_a?(Array)
        when "object" then value.is_a?(Hash)
        else true
        end
      end

      NO_KEY = Object.new.freeze

      # What stands for a plain value, a string, a finite number, a boolean or null, in a set of choices, where
      # numbers are doubles as they are everywhere in the package, or NO_KEY for any other value.
      def enum_key(value)
        case value
        when String, nil, true, false then value
        when Integer, Float
          number = value.to_f
          number.finite? ? (number.zero? ? 0.0 : number) : NO_KEY
        else NO_KEY
        end
      end

      # The choices of an enum as a set, when every one is a plain value, or nil.
      def enum_set(options)
        keys = options.map { |option| enum_key(option) }
        return nil if keys.any? { |key| key.equal?(NO_KEY) }

        keys.to_h { |key| [key, true] }.freeze
      end

      def compile_rules(node, resolver)
        return compile_reference(node, resolver) if node[:schema].is_a?(String)
        return compile_one_of(node, resolver) if node[:oneOf].is_a?(Array)

        names = Keywords.read_keywords(node)
        # Keywords that read can change what a node's type takes, so such a node keeps the general rules.
        own = of_type = names.empty? ? compile_typed(node, resolver) : compile_typed_by_value(node, resolver)
        # A listed date, timestamp or version must still be one, so its typed rules run after the value matches.
        typed = node.key?(:format) ? own : nil
        if node.key?(:const)
          constant = node[:const]
          return lambda do |value, run, at|
            if !Values.same?(value, constant)
              report(run, at, "const", { const: Values.frozen_copy(constant) })
            elsif typed
              typed.call(value, run, at)
            end
          end
        end
        listed = lambda do |options, value, run, at, set = nil|
          # Plain choices are a lookup, and the deep comparison words the issue when it finds nothing.
          if (set && (key = enum_key(value)) != NO_KEY && set.key?(key)) || options.any? { |option| Values.same?(value, option) }
            typed&.call(value, run, at)
          else
            params = { options: Values.frozen_copy(options) }
            put_titles(params, options.map { |option| option_entry(node, option) })
            report(run, at, "enum", params)
          end
        end
        unless names.empty?
          return lambda do |value, run, at|
            # An SDK whose evaluations read nothing for a package cannot say what a source holds,
            # while a table written in place, with a key from a field beside it, needs none of it.
            unread = false
            reader = run.read || lambda { |_source|
              unread = true
              ABSENT
            }
            found = Keywords.resolve(node, names, reader, at.around)
            if unread || found.problem
              if found.problem && !unread
                resolver.fail_read(run.schema, found.problem)
              else
                resolver.unsupported_keyword(run.schema, names.first.to_s)
              end
              next report(run, at, "refineError", {})
            end
            found.skipped.each { |skipped| resolver.read_skipped(run.schema, skipped) }
            rules = found.rules
            if rules[:enum].is_a?(Array)
              listed.call(rules[:enum], value, run, at)
            else
              of_type.call(value, run, at, rules)
            end
          end
        end
        if node[:enum].is_a?(Array)
          options = node[:enum]
          set = enum_set(options)
          return ->(value, run, at) { listed.call(options, value, run, at, set) }
        end
        own
      end

      def compile_reference(node, resolver)
        key = node[:schema]
        lambda do |value, run, at|
          following = run.following
          level = at.level
          # A walk only goes deeper into the value, so the same key at the same depth is the same value.
          loops = run.depth >= MAX_REFERENCE_DEPTH
          index = following.length - 2
          while !loops && index >= 0
            loops = following[index] == key && following[index + 1] == level
            index -= 2
          end
          if loops
            resolver.reference_too_deep(run.schema)
            next report(run, at, "refineError", {})
          end
          target = reference_of(node, resolver)
          next report(run, at, "schemaNotFound", { schema: key }) unless target

          run.depth += 1
          following.push(key, level)
          begin
            resolver.compile(target).call(value, run, at)
          ensure
            run.depth -= 1
            following.pop(2)
          end
        end
      end

      # A node's rules by its type, for a node whose keywords read nothing: a node with a known type is
      # compiled to the validator of that type alone, which checks the kind once and runs only that type's keywords.
      def compile_typed(node, resolver)
        case node[:type]
        when "string" then typed_string(node, resolver)
        when "integer", "number" then typed_number(node)
        when "array" then compile_array(node, resolver, true)
        when "object" then compile_object(node, resolver, true)
        when "boolean"
          ->(value, run, at) { report(run, at, "type", { type: "boolean", received: Values.kind_of(value) }) unless value == true || value == false }
        else compile_typed_by_value(node, resolver)
        end
      end

      # A node's rules by its type, for rules a node's keywords can change: the type itself, then the keywords
      # that type takes, which are those of the value's own kind when the node has no type.
      def compile_typed_by_value(node, resolver)
        type = node[:type].is_a?(String) ? node[:type] : nil
        # A type this port does not know, a value that is not text among them, fails every value.
        unknown = node.key?(:type) && !TYPES.include?(type)
        # With a type, only its own keywords can apply, so only they are compiled.
        string = type.nil? || type == "string" ? compile_string(node, resolver) : nil
        number = type.nil? || type == "integer" || type == "number" ? compile_number(node) : nil
        array = type.nil? || type == "array" ? compile_array(node, resolver) : nil
        object = type.nil? || type == "object" ? compile_object(node, resolver) : nil
        lambda do |value, run, at, rules = nil|
          if unknown || (type && !type_matches?(type, value))
            report(run, at, "type", { type: node[:type], received: Values.kind_of(value) })
            next
          end
          case value
          when String then string&.call(value, run, at, rules)
          when Integer, Float then number&.call(value, run, at, rules)
          when Array then array&.call(value, run, at, rules)
          when Hash then object&.call(value, run, at)
          end
        end
      end

      # The value at a dot path inside a value, through own keys only, for input leaves and reads, or ABSENT.
      def read_input(value, path)
        path.to_s.split(".", -1).reduce(value) do |current, part|
          case current
          when Hash
            return ABSENT unless current.key?(part)

            current[part]
          when Array
            # A list's own keys are its indexes and its length, as JavaScript reads items.0.name.
            next current.length if part == "length"
            return ABSENT unless Paths::INDEX.match?(part) && part.to_i < current.length

            current[part.to_i]
          else
            return ABSENT
          end
        end
      end

      # Readers for input leaves, which read the value at the node whose conditions they answer.
      def input_reader(value)
        ->(path) { read_input(value, path) }
      end

      # The first branch of a node's oneOf written in place that passes a test.
      def branch_with(node, &test)
        node[:oneOf].is_a?(Array) ? node[:oneOf].find(&test) : nil
      end

      # Where the rule an issue reports sits in a node's rules, such as properties.taxId.pattern, and
      # whether the walk reached it, which it does not through a reference.
      def rule_of(rules, path, code, params, resolver)
        # A missing or an extra key is a rule of the object around it.
        steps = %w[required additionalProperties].include?(code) ? path[0...-1] : path
        at = []
        current = rules
        steps.each do |step|
          node = current.is_a?(Hash) ? current : {}
          properties = node[:properties]
          if step.is_a?(String) && properties.is_a?(Hash) && properties.key?(step.to_sym)
            at.push("properties", step)
            current = properties[step.to_sym]
          elsif step.is_a?(Integer) && node[:items].is_a?(Hash)
            at << "items"
            current = node[:items]
          elsif node[:additionalProperties].is_a?(Hash)
            at << "additionalProperties"
            current = node[:additionalProperties]
          else
            branch = branch_with(node) { |each| !child(child(each, :properties), step.to_s.to_sym).nil? }
            return [at, false] unless branch

            at.push("oneOf", ANY_BRANCH, "properties", step)
            current = branch[:properties][step.to_s.to_sym]
          end
        end
        # A reference's rules are the schema's it leads to, where a change to this use names itself.
        return [at, false] if current.is_a?(Hash) && current[:schema].is_a?(String)

        case code
        when "required"
          key = params[:key]
          trigger = params[:dependentOn]
          list = trigger.nil? ? [:required] : [:dependentRequired, trigger.to_sym]
          asks = lambda do |holder|
            keys = list.reduce(holder) { |held, name| child(held, name) }
            keys.is_a?(Array) && keys.include?(key)
          end
          holder = current.is_a?(Hash) ? current : {}
          texts = list.map(&:to_s)
          # A variant can ask for its own fields.
          # Which variant it is, is always asked for while there are variants, so only a change to which branches there
          # are is about it, never one inside a branch.
          if Variants.variants_of(holder, resolver)&.key == key
            return [at.push("oneOf", ANY_BRANCH), false]
          elsif !asks.call(holder) && branch_with(holder, &asks)
            at.push("oneOf", ANY_BRANCH, *texts)
          else
            at.push(*texts)
          end
        when "additionalProperties" then at.push("properties", path.last.to_s)
        # The rule of a list of consts' enum issue is its oneOf, so a mutation that changes a branch is named.
        when "enum" then at << (current.is_a?(Hash) && current[:oneOf].is_a?(Array) ? "oneOf" : code)
        else at << code
        end
        [at, true]
      end

      # Whether an operation that reaches what an object requires has to do with the key an issue is about:
      # one that adds a key to the list, or takes one out, is about that key alone, while one that sets the
      # list is about all of it.
      def asks_for?(operation, rule, code, params)
        return true unless code == "required"

        own = operation[:own]
        return own.include?(params[:dependentOn] || params[:key]) if own

        operation[:path].length < rule.length || operation[:op] == "set" || operation[:value] == params[:key]
      end

      # Whether an operation's path reaches a rule, as a prefix of it or, when the rule was reached, beyond it.
      def reaches?(operation, rule, whole)
        operation.zip(rule).first([operation.length, rule.length].min).all? do |part, step|
          # A selector picks an item by its fields, as any item can.
          part.is_a?(Hash) || step == ANY_BRANCH || part == step
        end && (operation.length <= rule.length || whole)
      end

      def mutations?(node)
        node.is_a?(Hash) && node[:mutations].is_a?(Array) && !node[:mutations].empty?
      end

      MAX_MATCHES = 32

      # Which of a node's mutations match the value at it, as an id such as "0,2,". With a memo, a short list
      # the validation keeps of node, value and id, it asks once for a node and a value.
      def matching_mutations(node, value, match, memo = nil)
        if memo
          memo.each { |held| return held[2] if held[1].equal?(value) && held[0].equal?(node) }
        end
        # input reads the value at this node, so a mutation in address reads the address's own fields.
        reader = input_reader(value)
        id = +""
        node[:mutations].each_with_index do |mutation, index|
          id << "#{index}," if match.call(mutation.is_a?(Hash) ? mutation[:conditions] : nil, reader)
        end
        if memo
          memo.shift if memo.length >= MAX_MATCHES
          memo << [node, value, id]
        end
        id
      end

      # The indexes of the mutations an id such as "0,2," names, in order.
      def matched_of(id)
        id.split(",").map(&:to_i)
      end

      # The value a path of keys and indexes leads to in a node's rules, or nil.
      def value_at(rules, path)
        path.reduce(rules) do |current, part|
          if current.is_a?(Array) && part.is_a?(Integer) then current[part]
          elsif part.is_a?(String) then child(current, part.to_sym)
          else return nil
          end
        end
      end

      # The operations the SDK knows, whose paths must reach what they change. The SDK refuses any other.
      OPERATIONS = %w[set append appendUnique removeValue prepend before after remove].freeze
      NOT_THERE = Object.new.freeze

      # What one part of an operation's path reaches in a node's rules, or NOT_THERE.
      def reached_by(current, part)
        if current.is_a?(Array)
          return part >= 0 && part < current.length ? current[part] : NOT_THERE if part.is_a?(Integer)

          select = part.is_a?(Hash) ? part[:select] : nil
          property = select.is_a?(Hash) ? select[:property] : nil
          values = select.is_a?(Hash) ? select[:values] : nil
          return NOT_THERE unless property.is_a?(String) && values.is_a?(Array)

          # An item a selector picks, as the SDK picks it.
          current.each { |item| return item if item.is_a?(Hash) && item.key?(property.to_sym) && values.include?(item[property.to_sym]) }
          return NOT_THERE
        end
        return NOT_THERE unless current.is_a?(Hash) && part.is_a?(String) && current.key?(part.to_sym)

        current[part.to_sym]
      end

      # Whether an operation's path reaches what it changes, as lint requires: every part must be there, but for
      # a set that adds a key to an object, or an item at a list's end. The SDK applies a variable's operations
      # that reach nothing as if they did, and a schema's mutation that does is from a datafile lint never
      # checked, which fails closed.
      def operation_reaches?(rules, operation)
        path = operation[:path]
        current = rules
        path.each_with_index do |part, index|
          found = reached_by(current, part)
          if found.equal?(NOT_THERE)
            return false unless index == path.length - 1 && operation[:op] == "set"

            return current.is_a?(Array) ? part == current.length : (current.is_a?(Hash) && part.is_a?(String))
          end
          current = found
        end
        true
      end

      # Applies one mutation's operations in order, as the SDK does, each of which must reach what it changes. A
      # change past a reference stays with the reference instead, since the schema it leads to belongs to every
      # other use too, and can change on its own. There it must reach what it changes too.
      def apply_mutation(rules, mutation)
        operations = mutation[:operations]
        return Featurevisor.apply_variable_operations(rules, operations) unless operations.is_a?(Array)

        operations.each do |operation|
          applied = operation
          owner = operation.is_a?(Hash) ? past_reference(rules, operation[:path]) : nil
          known = operation.is_a?(Hash) && OPERATIONS.include?(operation[:op]) && operation[:path].is_a?(Array)
          if !owner && known && !operation_reaches?(rules, operation)
            raise ArgumentError, "Mutation #{mutation[:key].inspect} cannot apply #{operation[:op]} at #{operation[:path].inspect}, which reaches nothing"
          end
          if owner
            reference = value_at(rules, owner)
            change = operation.merge(path: operation[:path][owner.length..])
            held = reference[OVERRIDES]
            value = reference.merge(OVERRIDES => (held.is_a?(Array) ? held : []) + [{ key: mutation[:key], conditions: "*", operations: [change] }])
            if owner.empty?
              rules = value
              next
            end
            applied = { op: "set", path: owner, value: value }
          end
          rules = Featurevisor.apply_variable_operations(rules, [applied])
        end
        rules
      end

      # A node's rules with the mutations an id names applied in order, without mutations. The store keeps
      # them, so a view's nodes are the same object for the same mutations and their validators are kept.
      def mutated_rules(node, id, resolver)
        resolver.mutated(node, id) do
          rules = node.reject { |key, _| key == :mutations }
          matched_of(id).each { |index| rules = apply_mutation(rules, node[:mutations][index]) }
          raise ArgumentError, "Mutations of a schema node must keep it an object" unless rules.is_a?(Hash)

          rules
        end
      end

      # How many combinations of matching mutations a node keeps, since values choose them and their number
      # doubles with each mutation. Another one starts again, and shares the validators of every field its
      # mutations leave alone.
      MAX_COMBINATIONS = 256

      # The hashes and arrays of a node that known lacks, by identity, without looking inside one it holds.
      def parts_of(node, known = {})
        found = {}.compare_by_identity
        stack = [node]
        until stack.empty?
          each = stack.pop
          next unless each.is_a?(Hash) || each.is_a?(Array)
          next if known.key?(each) || found.key?(each)

          found[each] = true
          stack.concat(each.is_a?(Hash) ? each.values : each)
        end
        found
      end

      # What compiles one combination of a node's mutations. The nodes the mutations made are compiled here, so
      # they go when the combination does, and every other one by the store, which all of them share.
      class Combination < SimpleDelegator
        def initialize(resolver, made)
          super(resolver)
          @made = made
          @compiled = {}.compare_by_identity
        end

        def compile(node)
          return __getobj__.compile(node) unless @made.key?(node)

          @compiled[node] ||= Engine.compile_node(node, self)
        end
      end

      # A node whose rules change under conditions: each value is validated against the node with every
      # mutation whose conditions match applied, in order. Each combination of matches compiles once while the
      # node keeps it. An issue whose rule a matching mutation set or changed names the last such mutation.
      def compile_mutations(node, resolver)
        mutations = node[:mutations]
        # Each mutation's name, frozen, since the issues it names carry it to modules.
        names = mutations.map { |mutation| mutation.is_a?(Hash) && mutation[:key].is_a?(String) ? -mutation[:key] : mutation.is_a?(Hash) ? mutation[:key] : nil }
        variants = {}
        mutex = Mutex.new
        # The hashes and arrays of the node as written, found when a combination first compiles.
        written = nil
        lambda do |value, run, at|
          id = matching_mutations(node, value, run.match, run.matches)
          variant = mutex.synchronize { variants[id] }
          unless variant
            matched = matched_of(id)
            variant = begin
              rules = mutated_rules(node, id, resolver)
              made = parts_of(rules, written ||= parts_of(node))
              [compile_node(rules, Combination.new(resolver, made)), rules, matched, nil]
            rescue StandardError => error
              [nil, {}, [], error]
            end
            mutex.synchronize do
              variants.clear if variants.size >= MAX_COMBINATIONS
              variants[id] = variant
            end
          end
          validate, rules, matched, failure = variant
          if validate.nil?
            # Operations the interpreter refuses fail closed: no value can be shown to meet rules nobody can read.
            resolver.mutation_failed(run.schema, failure)
            report(run, at, "refineError", {})
            next
          end
          start = run.issues.length
          validate.call(value, run, at)
          # Without a matching mutation, no issue names one.
          next if matched.empty?

          (start...run.issues.length).each do |position|
            issue = run.issues[position]
            # A mutation inside the node applies last, so its claim stands.
            next unless issue.mutation.nil?

            # An issue entry's issue sits at its own path, so the mutation is one that changed issues.
            refine = issue.code == "refine"
            rule, whole = refine ? [nil, nil] : rule_of(rules, issue.path[at.level..] || [], issue.code, issue.params, resolver)
            matched.reverse_each do |index|
              named = (mutations[index][:operations] || []).any? do |operation|
                path = operation.is_a?(Hash) ? operation[:path] : nil
                next false unless path.is_a?(Array)

                if refine then path.include?("issues")
                else reaches?(path, rule, whole) && asks_for?(operation, rule, issue.code, issue.params)
                end
              end
              next unless named

              run.issues[position] = issue.with(mutation: names[index])
              break
            end
          end
        end
      end

      # Conditions as a tree, since datafiles can carry them as JSON text, as features' are.
      def condition_tree(conditions)
        # As the SDK reads it, white space may come first.
        return conditions unless conditions.is_a?(String) && /\A\s*[{\["]/.match?(conditions)

        JSON.parse(conditions, symbolize_names: true)
      rescue JSON::ParserError
        nil
      end

      # Whether conditions read anything but the value validated: a segment, an attribute, a variable or a feature.
      def reads_outside?(conditions)
        tree = condition_tree(conditions)
        return tree.any? { |item| reads_outside?(item) } if tree.is_a?(Array)
        return tree.is_a?(String) && tree != "*" unless tree.is_a?(Hash)

        groups = %i[and or not].select { |group| tree.key?(group) }
        return groups.any? { |group| reads_outside?(tree[group]) } unless groups.empty?

        from = tree[:valueFrom]
        tree[:input].nil? || (from.is_a?(Hash) && from[:input].nil?)
      end

      # Whether conditions read the value validated, in an input or a valueFrom, at any depth.
      def reads_input?(conditions)
        found = false
        inputs_of(conditions) { found = true }
        found
      end

      # Calls back with the input paths conditions read, in input and valueFrom, through every group.
      def inputs_of(conditions, &found)
        conditions = condition_tree(conditions)
        conditions.each { |item| inputs_of(item, &found) } if conditions.is_a?(Array)
        return unless conditions.is_a?(Hash)

        found.call(conditions[:input]) if conditions[:input].is_a?(String)
        from = conditions[:valueFrom]
        found.call(from[:input]) if from.is_a?(Hash) && from[:input].is_a?(String)
        %i[and or not].each { |group| inputs_of(conditions[group], &found) }
      end

      # An entry's params for its message: each literal as written, and each read answered, an input from
      # the value at the entry's node. One with no value is left out, so the message fills it with nothing.
      def entry_params(params, value, read)
        resolved = {}
        params.each do |name, param|
          next if name == :refine || name == :title

          found = param.is_a?(Hash) ? Keywords.read_source(param, read || ->(_source) { ABSENT }, value) : param
          resolved[name] = found unless found.equal?(ABSENT)
        end
        resolved
      end

      # An object's issues: after its own rules, each entry whose conditions match reports its issue at its
      # path, with that field's title and the messages around it. An entry waits while an issue of shape sits
      # at or inside its path, or anywhere in the object for an entry without one, as a check in code does,
      # or at or inside a field its conditions read, whose value it could not trust.
      def compile_issues(node, rules, resolver)
        entries = node[:issues]
        waits = entries.map do |entry|
          next [[]] unless entry.is_a?(Hash)

          # Frozen, since the entry's issue path holds its own path's keys.
          own = [entry[:path].is_a?(String) && !entry[:path].empty? ? entry[:path].split(".").map { |part| -part } : []]
          inputs_of(entry[:conditions]) { |path| own << path.split(".") }
          own
        end
        lambda do |value, run, at|
          before = run.shapes.length
          rules.call(value, run, at)
          next unless value.is_a?(Hash)

          found = run.shapes[before..].map { |path| path.drop(at.level) }
          next if run.entries_above && at.level >= run.entries_above

          reader = input_reader(value)
          entries.each_with_index do |entry, index|
            next if found.any? { |path| waits[index].any? { |wait| Paths.at_or_inside?(path, wait) } }
            next unless entry.is_a?(Hash) && run.match.call(entry[:conditions], reader)

            # The entry's own path, read once with the fields it waits for.
            parts = waits[index].first
            next if run.reading&.excludes?(node, parts, value)

            scopes = at.lookup.scopes.dup
            field = node
            held = value
            parts.each_with_index do |part, depth|
              field = child(child(resolve_node(field, resolver, held), :properties), part.to_sym)
              held = Values.child_of(held, part)
              own_scopes(field, at.mlevel + depth + 1, resolver, scopes)
            end
            title = parts.empty? ? at.lookup.title : title_of(field, resolver)
            # An entry about the node itself is titled, and names its key, as the node's rules are.
            list_title, value_key = at.lookup.list_title, at.value_key if parts.empty?
            target = Position.new(at.path + parts, lookup(at.lookup.mpath + parts, scopes, title,
                                                          entry[:message].is_a?(String) ? entry[:message] : nil,
                                                          list_title, value_key), nil)
            # The entry's own params, read only now that it reports, never over refine or title.
            params = entry[:params].is_a?(Hash) ? entry_params(entry[:params], value, run.read) : {}
            report(run, target, "refine", params.merge(refine: entry[:key]))
          end
        end
      end

      # A keyword that holds a list, dependentRequired, whose fields each do, or one that says how a field is
      # read, when it holds anything else.
      def unknown_shape(node)
        LIST_KEYWORDS.each { |keyword| return keyword.to_s if node.key?(keyword) && !node[keyword].is_a?(Array) }
        READING_KEYWORDS.each do |keyword, allowed|
          return keyword.to_s if node.key?(keyword) && !allowed.include?(node[keyword])
        end
        return nil unless node.key?(:dependentRequired)

        dependent = node[:dependentRequired]
        return "dependentRequired" unless dependent.is_a?(Hash)

        other = dependent.keys.find { |key| !dependent[key].is_a?(Array) }
        other ? "dependentRequired.#{other}" : nil
      end

      # What a node holds that this release cannot read, a key or a format, as [keyword, format], or nil.
      # Keys under annotations and messages are not keywords, so a newer annotation never fails a schema.
      def unsupported_in(node)
        node.each_key { |key| return [key.to_s, nil] unless KNOWN.key?(key) }
        read = unknown_shape(node) || Keywords.unsupported_read(node)
        return [read, nil] if read
        return ["format", node[:format].to_s] if node.key?(:format) && !Formats::NAMES.include?(node[:format])

        nil
      end

      # The first construct in a node's mutations' and issue entries' conditions that the SDK does not know, or nil.
      def unsupported_conditions(node, resolver)
        [node[:mutations], node[:issues]].each do |list|
          next unless list.is_a?(Array)

          list.each do |entry|
            construct = entry.is_a?(Hash) ? resolver.unsupported_condition(entry[:conditions]) : nil
            return construct if construct
          end
        end
        nil
      end

      # Compiles a schema node into a validator, with its messages and title in scope.
      def compile_node(node, resolver)
        return NOTHING unless node.is_a?(Hash)

        # A keyword from a newer release fails the node closed, rather than letting through what its rule would refuse.
        keyword, format = unsupported_in(node)
        if keyword
          return lambda do |_value, run, at|
            resolver.unsupported_keyword(run.schema, keyword, format)
            report(run, at, "refineError", {})
          end
        end
        # Conditions holding a construct the SDK does not read would not match, so a rule that tightens what the node
        # accepts would let through what it refuses: the node fails closed instead.
        construct = unsupported_conditions(node, resolver)
        if construct
          return lambda do |_value, run, at|
            resolver.unsupported_keyword(run.schema, "conditions", nil, construct)
            report(run, at, "refineError", {})
          end
        end
        return compile_mutations(node, resolver) if mutations?(node)

        rules = compile_rules(node, resolver)
        rules = compile_issues(node, rules, resolver) if node[:issues].is_a?(Array) && !node[:issues].empty?
        messages = node[:messages].is_a?(Hash) ? node[:messages] : nil
        title = own_title(node[:annotations])
        return rules if messages.nil? && title.nil?

        # The scopes of the last place met, kept for the next one at the same depth with the same scopes above it.
        last = nil
        lambda do |value, run, at|
          above = at.scopes
          before = at.title
          scopes = above
          if messages
            held = last
            if held && held[0].equal?(above) && held[1] == at.mlevel
              scopes = held[2]
            else
              scopes = above + [Messages::Scope.new(messages, at.mlevel)]
              last = [above, at.mlevel, scopes].freeze
            end
          end
          # A reference's own title wins over the title of the schema it references. The place is put back after.
          at.word(scopes, before.nil? ? title : before)
          rules.call(value, run, at)
          at.word(above, before)
        end
      end
    end
  end
end
