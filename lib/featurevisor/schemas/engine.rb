# frozen_string_literal: true

module Featurevisor
  module Schemas
    # Compiles schema nodes, as the datafile holds them, into validators: the port of the JavaScript package's engine.
    module Engine
      # One validation: where issues go and how they are worded.
      class Run
        attr_reader :schema, :sources, :issues, :match
        attr_accessor :translate, :failed, :shapes, :trial, :depth

        # match answers conditions in the schema's package evaluation, with the context its modules leave.
        def initialize(schema, sources, translate, match, trial: false, depth: 0)
          @schema = schema
          @sources = sources
          @translate = translate
          @match = match
          @issues = []
          @trial = trial
          @failed = false
          # The paths of the issues of shape found so far, which hold back the issues entries that read them.
          @shapes = []
          # How many references the walk follows at this point, which only a value nested as deep can need.
          @depth = depth
        end

        def trial_run
          Run.new(schema, sources, translate, match, trial: true, depth: depth)
        end
      end

      Position = Struct.new(:path, :lookup)

      # The nodes a oneOf's branches resolved to, and the branch that takes each kind of value when no two take the same.
      OneOfKinds = Struct.new(:nodes, :by_kind)

      # The most references a validation follows inside one another, which limits how deep a value can
      # nest through them: a tree whose nodes each reference the tree's schema can be 128 levels deep. A loop
      # of references at one value, which lint rejects, reaches the limit too. Past it, the walk fails closed.
      MAX_REFERENCE_DEPTH = 128

      # Issues after which an object's issues could not trust the values they compare, format among them,
      # since the operators that read timestamps and versions cannot compare a value that is neither.
      SHAPE_CODES = %w[type required enum const additionalProperties oneOf schemaNotFound format].freeze
      TYPES = %w[string integer number boolean array object].freeze
      NOTHING = ->(_value, _run, _at) {}

      module_function

      def lookup(mpath, scopes, title = nil, own = nil)
        Messages::Lookup.new(mpath, scopes, title, own)
      end

      # Reports an issue at a position, worded by the messages around it. An own message, a check's, wins over every other.
      def report(run, at, code, params, own = nil)
        path = at.path
        found = at.lookup
        run.failed = true
        run.shapes << path if SHAPE_CODES.include?(code)
        return if run.trial

        # The field's title, so a message can say {title} is required.
        params = params.merge(title: found.title) unless found.title.nil?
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

      # A node's annotations, over those of the schema it references, so the reference's own win.
      def annotations_of(node, resolver, seen = [])
        return nil unless node.is_a?(Hash)

        own = node[:annotations].is_a?(Hash) ? node[:annotations] : nil
        key = node[:schema]
        return own unless key.is_a?(String) && !seen.include?(key)

        referenced = annotations_of(resolver.node(key), resolver, seen + [key])
        return referenced.merge(own) if referenced && own

        own || referenced
      end

      def title_of(node, resolver)
        title = annotations_of(node, resolver)&.[](:title)
        title.is_a?(String) ? title : nil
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
        own_scopes(resolver.node(key), base, resolver, scopes, seen + [key]) if key.is_a?(String) && !seen.include?(key)
        scopes
      end

      # The node a reference resolves to, through any chain of references.
      def resolve_node(node, resolver)
        # The references followed, kept only for a node that is one.
        seen = nil
        current = node
        while current.is_a?(Hash)
          key = current[:schema]
          return current unless key.is_a?(String)
          return nil if seen&.include?(key)

          (seen ||= []) << key
          current = resolver.node(key)
        end
        nil
      end

      def branch_kinds(resolved)
        return nil if resolved[:oneOf].is_a?(Array)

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

      def compile_const_list(node, resolver)
        branches = node[:oneOf]
        lambda do |value, run, at|
          options = branches.map { |branch| resolve_node(branch, resolver)&.[](:const) }
          next if options.any? { |option| Values.same?(value, option) }

          params = { options: options }
          put_titles(params, branches.map { |branch| annotations_of(branch, resolver) })
          report(run, at, "enum", params)
        end
      end

      def compile_one_of(node, resolver)
        return compile_const_list(node, resolver) if const_list?(node, resolver)

        branch_nodes = node[:oneOf]
        branches = branch_nodes.map { |branch| compile_node(branch, resolver) }
        cached = nil
        # What the branches take, read each time the nodes they resolve to change, since a branch's reference can resolve to another schema.
        kinds_now = lambda do
          nodes = branch_nodes.map { |branch| resolve_node(branch, resolver) }
          current = cached
          next current if current && current.nodes.each_with_index.all? { |resolved, index| resolved.equal?(nodes[index]) }

          # Disjoint when every branch can say what it takes and no kind repeats across them.
          by_kind = {}
          disjoint = true
          nodes.each_with_index do |resolved, index|
            kinds = resolved && branch_kinds(resolved)
            if kinds.nil?
              disjoint = false
            else
              kinds.each { |kind| by_kind.key?(kind) ? (disjoint = false) : (by_kind[kind] = index) }
            end
            break unless disjoint
          end
          cached = OneOfKinds.new(nodes, disjoint ? by_kind : nil)
        end
        lambda do |value, run, at|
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
          matches = branches.count do |branch|
            trial = run.trial_run
            branch.call(value, trial, at)
            !trial.failed
          end
          report(run, at, "oneOf", { matches: matches }) unless matches == 1
        end
      end

      def number_keyword(node, key)
        Values.number?(node[key]) ? node[key] : nil
      end

      def compile_string(node, resolver)
        min_length = number_keyword(node, :minLength)
        max_length = number_keyword(node, :maxLength)
        format = node[:format]
        source = node[:pattern].is_a?(String) ? node[:pattern] : nil
        pattern = source && Patterns.compile(source)
        lambda do |value, run, at|
          if format == "date-time" ? Featurevisor::Conditions.portable_timestamp(value).nil? : format == "semver" && !Featurevisor.valid_version?(value)
            report(run, at, "format", { format: format })
          end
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

      def compile_number(node)
        minimum = number_keyword(node, :minimum)
        maximum = number_keyword(node, :maximum)
        lambda do |value, run, at|
          report(run, at, "minimum", { minimum: minimum, value: value }) if minimum && value.to_f < minimum.to_f
          report(run, at, "maximum", { maximum: maximum, value: value }) if maximum && value.to_f > maximum.to_f
        end
      end

      def compile_array(node, resolver)
        min_items = number_keyword(node, :minItems)
        max_items = number_keyword(node, :maxItems)
        items = node.key?(:items) ? compile_node(node[:items], resolver) : nil
        unique = node[:uniqueItems] == true
        lambda do |value, run, at|
          report(run, at, "minItems", { minItems: min_items, count: value.length }) if min_items && value.length < min_items
          report(run, at, "maxItems", { maxItems: max_items, count: value.length }) if max_items && value.length > max_items
          if unique
            repeated = (1...value.length).find { |index| (0...index).any? { |earlier| Values.same?(value[earlier], value[index]) } }
            report(run, at, "uniqueItems", { index: repeated }) if repeated
          end
          mpath = at.lookup.mpath + ["[]"]
          value.each_with_index do |item, index|
            position = Position.new(at.path + [index], lookup(mpath, at.lookup.scopes))
            if items
              items.call(item, run, position)
            elsif !item.is_a?(String)
              # An array without items holds strings only.
              report(run, position, "type", { type: "string", received: Values.kind_of(item) })
            end
          end
        end
      end

      def compile_object(node, resolver)
        properties = node[:properties].is_a?(Hash) ? node[:properties] : nil
        # Fields by their names as strings, the keys of the values validated.
        fields = (properties || {}).to_h { |key, property| [key.to_s, property] }
        compiled = fields.transform_values { |property| compile_node(property, resolver) }
        # Frozen, since a missing key's issue path holds it.
        required = node[:required].is_a?(Array) ? node[:required].grep(String).map { |key| -key } : []
        has_additional = node.key?(:additionalProperties)
        additional = node[:additionalProperties]
        compiled_additional = additional.is_a?(Hash) ? compile_node(additional, resolver) : nil
        lambda do |value, run, at|
          # Each key required lists must be there, whatever properties holds.
          required.each do |key|
            next if value.key?(key)

            missing = missing_field(at.path + [key], at.lookup.mpath + [key], at.lookup.scopes, fields[key], resolver)
            report(run, missing, "required", { key: key })
          end
          value.each do |key, child|
            if compiled.key?(key)
              compiled[key].call(child, run, Position.new(at.path + [key], lookup(at.lookup.mpath + [key], at.lookup.scopes)))
            elsif additional == true
              next
            elsif compiled_additional
              compiled_additional.call(child, run, Position.new(at.path + [key], lookup(at.lookup.mpath + ["*"], at.lookup.scopes)))
            elsif properties || has_additional
              # Anything but true or a schema, false included, takes no key beyond properties. An extra key
              # has no field of its own, so the object that rejects it words its issue, without a title.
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
        Position.new(at.path + [key], lookup(at.lookup.mpath, at.lookup.scopes))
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

      def compile_rules(node, resolver)
        reference = node[:schema]
        if reference.is_a?(String)
          return lambda do |value, run, at|
            if run.depth >= MAX_REFERENCE_DEPTH
              resolver.reference_too_deep(run.schema)
              next report(run, at, "refineError", {})
            end
            target = resolver.resolve(reference)
            next report(run, at, "schemaNotFound", { schema: reference }) unless target

            run.depth += 1
            begin
              target.last.call(value, run, at)
            ensure
              run.depth -= 1
            end
          end
        end
        return compile_one_of(node, resolver) if node[:oneOf].is_a?(Array)

        # A listed timestamp must still be one, so its typed rules run after the value matches.
        typed = node[:format] == "date-time" ? compile_typed(node, resolver) : nil
        if node.key?(:const)
          constant = node[:const]
          return lambda do |value, run, at|
            if !Values.same?(value, constant)
              report(run, at, "const", { const: constant })
            elsif typed
              typed.call(value, run, at)
            end
          end
        end
        if node[:enum].is_a?(Array)
          options = node[:enum]
          return lambda do |value, run, at|
            if options.any? { |option| Values.same?(value, option) }
              typed&.call(value, run, at)
              next
            end
            params = { options: options }
            put_titles(params, options.map { |option| option_entry(node, option) })
            report(run, at, "enum", params)
          end
        end
        compile_typed(node, resolver)
      end

      # A node's rules by its type: the type itself, then the keywords that type takes.
      def compile_typed(node, resolver)
        type = node[:type].is_a?(String) ? node[:type] : nil
        # A type this port does not know, a value that is not text among them, fails every value.
        unknown = node.key?(:type) && !TYPES.include?(type)
        # With a type, only its own keywords can apply, so only they are compiled.
        string = type.nil? || type == "string" ? compile_string(node, resolver) : nil
        number = type.nil? || type == "integer" || type == "number" ? compile_number(node) : nil
        array = type.nil? || type == "array" ? compile_array(node, resolver) : nil
        object = type.nil? || type == "object" ? compile_object(node, resolver) : nil
        lambda do |value, run, at|
          if unknown || (type && !type_matches?(type, value))
            report(run, at, "type", { type: node[:type], received: Values.kind_of(value) })
            next
          end
          case value
          when String then string&.call(value, run, at)
          when Integer, Float then number&.call(value, run, at)
          when Array then array&.call(value, run, at)
          when Hash then object&.call(value, run, at)
          end
        end
      end

      # The value at a dot path inside a value, for input leaves, or Values::ABSENT.
      def read_input(value, path)
        path.to_s.split(".", -1).reduce(value) do |current, part|
          case current
          when Hash
            return Values::ABSENT unless current.key?(part)

            current[part]
          when Array
            # A list's own keys are its indexes and its length, as JavaScript reads items.0.name.
            next current.length if part == "length"
            return Values::ABSENT unless Paths::INDEX.match?(part) && part.to_i < current.length

            current[part.to_i]
          else
            return Values::ABSENT
          end
        end
      end

      # Readers for input leaves, which read the value at the node whose conditions they answer.
      def input_reader(value)
        ->(path) { read_input(value, path) }
      end

      # Where the rule an issue reports sits in a node's rules, such as
      # properties.taxId.pattern, and whether the walk reached it, which it does
      # not through a reference or a oneOf.
      def rule_of(rules, path, code)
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
            return [at, false]
          end
        end
        case code
        when "required" then at << "required"
        when "additionalProperties" then at.push("properties", path.last.to_s)
        else at << code
        end
        [at, true]
      end

      # Whether an operation's path reaches a rule, as a prefix of it or, when the rule was reached, beyond it.
      def reaches?(operation, rule, whole)
        operation.zip(rule).first([operation.length, rule.length].min).all? do |part, step|
          # A selector picks an item by its fields, as any item can.
          part.is_a?(Hash) || part == step
        end && (operation.length <= rule.length || whole)
      end

      def mutations?(node)
        node.is_a?(Hash) && node[:mutations].is_a?(Array) && !node[:mutations].empty?
      end

      # Which of a node's mutations match the value at it, as an id such as "0,2,".
      def matching_mutations(node, value, match)
        # input reads the value at this node, so a mutation in address reads the address's own fields.
        reader = input_reader(value)
        node[:mutations].each_with_index.map do |mutation, index|
          match.call(mutation.is_a?(Hash) ? mutation[:conditions] : nil, reader) ? "#{index}," : ""
        end.join
      end

      # The indexes of the mutations an id such as "0,2," names, in order.
      def matched_of(id)
        id.split(",").map(&:to_i)
      end

      # A node's rules with the mutations an id names applied in order, without mutations. The store keeps
      # them, so a view's nodes are the same object for the same mutations and their validators are kept.
      def mutated_rules(node, id, resolver)
        resolver.mutated(node, id) do
          rules = node.reject { |key, _| key == :mutations }
          matched_of(id).each do |index|
            rules = Featurevisor.apply_variable_operations(rules, node[:mutations][index][:operations])
          end
          raise ArgumentError, "Mutations of a schema node must keep it an object" unless rules.is_a?(Hash)

          rules
        end
      end

      # A node whose rules change under conditions: each value is validated
      # against the node with every mutation whose conditions match applied, in
      # order. Each combination of matches compiles once and is kept for the node.
      # An issue whose rule a matching mutation set or changed names the last such mutation.
      def compile_mutations(node, resolver)
        mutations = node[:mutations]
        # Each mutation's name, frozen, since the issues it names carry it to modules.
        names = mutations.map { |mutation| mutation.is_a?(Hash) && mutation[:key].is_a?(String) ? -mutation[:key] : mutation.is_a?(Hash) ? mutation[:key] : nil }
        variants = {}
        mutex = Mutex.new
        lambda do |value, run, at|
          id = matching_mutations(node, value, run.match)
          variant = mutex.synchronize { variants[id] }
          unless variant
            matched = matched_of(id)
            variant = begin
              rules = mutated_rules(node, id, resolver)
              [compile_node(rules, resolver), rules, matched, nil]
            rescue StandardError => error
              [nil, {}, [], error]
            end
            mutex.synchronize { variants[id] = variant }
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
            sets = if issue.code == "refine"
                     ->(path) { path.include?("issues") }
                   else
                     rule, whole = rule_of(rules, issue.path[at.path.length..] || [], issue.code)
                     ->(path) { reaches?(path, rule, whole) }
                   end
            matched.reverse_each do |index|
              mutation = mutations[index]
              paths = (mutation[:operations] || []).map { |operation| operation.is_a?(Hash) ? operation[:path] || [] : [] }
              next unless paths.any?(&sets)

              run.issues[position] = issue.with(mutation: names[index])
              break
            end
          end
        end
      end

      # An object's issues: after its own rules, each entry whose conditions match
      # reports its issue at its path, with that field's title and the messages
      # around it. An entry waits while an issue of shape sits at or inside its
      # path, or anywhere in the object for an entry without one, as a check in
      # code does, or at or inside a field its conditions read.
      def compile_issues(node, rules, resolver)
        entries = node[:issues]
        waits = entries.map do |entry|
          next [[]] unless entry.is_a?(Hash)

          # Frozen, since the entry's issue path holds its own path's keys.
          own = [entry[:path].is_a?(String) && !entry[:path].empty? ? entry[:path].split(".").map { |part| -part } : []]
          Views.inputs_of(entry[:conditions]) { |path| own << path.split(".") }
          own
        end
        lambda do |value, run, at|
          before = run.shapes.length
          rules.call(value, run, at)
          next unless value.is_a?(Hash)

          found = run.shapes[before..].map { |path| path.drop(at.path.length) }
          reader = input_reader(value)
          entries.each_with_index do |entry, index|
            next if found.any? { |path| waits[index].any? { |wait| Paths.at_or_inside?(path, wait) } }
            next unless entry.is_a?(Hash) && run.match.call(entry[:conditions], reader)

            # The entry's own path, read once with the fields it waits for.
            parts = waits[index].first
            scopes = at.lookup.scopes.dup
            field = node
            parts.each_with_index do |part, depth|
              field = resolve_node(field, resolver)&.dig(:properties, part.to_sym)
              own_scopes(field, at.lookup.mpath.length + depth + 1, resolver, scopes)
            end
            title = parts.empty? ? at.lookup.title : title_of(field, resolver)
            target = Position.new(at.path + parts, lookup(at.lookup.mpath + parts, scopes, title,
                                                          entry[:message].is_a?(String) ? entry[:message] : nil))
            report(run, target, "refine", { refine: entry[:key] })
          end
        end
      end

      # Compiles a schema node into a validator, with its messages and title in scope.
      def compile_node(node, resolver)
        return NOTHING unless node.is_a?(Hash)
        return compile_mutations(node, resolver) if mutations?(node)

        rules = compile_rules(node, resolver)
        rules = compile_issues(node, rules, resolver) if node[:issues].is_a?(Array) && !node[:issues].empty?
        messages = node[:messages].is_a?(Hash) ? node[:messages] : nil
        title = node.dig(:annotations, :title)
        title = nil unless title.is_a?(String)
        return rules if messages.nil? && title.nil?

        lambda do |value, run, at|
          scopes = messages ? at.lookup.scopes + [Messages::Scope.new(messages, at.lookup.mpath.length)] : at.lookup.scopes
          # A reference's own title wins over the title of the schema it references.
          found = lookup(at.lookup.mpath, scopes, at.lookup.title.nil? ? title : at.lookup.title, at.lookup.own)
          rules.call(value, run, Position.new(at.path, found))
        end
      end
    end
  end
end
