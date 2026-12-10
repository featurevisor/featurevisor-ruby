# frozen_string_literal: true

module Featurevisor
  module Schemas
    # A schema's handle, or a field's. Everything it does reads the current
    # datafile when it is used, so one handle stays right for the life of an
    # application, and handles are safe to share between threads.
    class Handle
      View = Struct.new(:values, :context, :start)
      Check = Struct.new(:key, :message, :kind, :steps, :reads, :callable, :path)
      # Shared by every valid answer, which has no issues to list.
      NO_ISSUES = [].freeze
      # The matcher of a run whose evaluation failed before its block ran, which no condition reaches.
      NO_MATCH = ->(_conditions, _reader) { false }
      private_constant :NO_ISSUES, :NO_MATCH

      # The schema's key, such as "signUp".
      attr_reader :key
      # The field's path in its schema, such as "address.city" or "items[].name", or empty for the schema.
      attr_reader :path

      def initialize(schemas, key, options = nil, steps = [], view = nil)
        @schemas = schemas
        @key = key
        @options = options || {}
        @form = Messages.form_messages(@options[:messages])
        @steps = steps
        @path = Paths.format_steps(steps)
        @view = view
        @mutex = Mutex.new
        @handles = {}
        @located = nil
        @memo = nil
        # The schema's node and its valid answer, made once per node and shared, frozen.
        @valid_answer = nil
      end

      # Its own key in the object it sits in, such as "city", or empty for the schema itself.
      def name
        @steps.empty? ? "" : @steps.last.part
      end

      # Validates a value: hashes with string or symbol keys, arrays and
      # primitives, or a Struct. Checks in code run in order, after the rules.
      def validate(value, context: nil)
        input = Values.plain(value)
        # The rules run in the schema's evaluation, and checks in code after it.
        run, located = answered(context, input)
        checks = located ? self.checks : []
        return Result.new(value, run.issues.freeze) if checks.empty?

        rule_issues = run.issues.dup
        # In a view from the root, a field's checks see the whole input with the value in its place,
        # as they would validating the schema, and the issues of the fields they read hold them back.
        whole = root_view?
        check_input = whole ? Views.place(@view.values, @steps, input) : input
        read_issues = whole ? root_rule_issues(check_input, context) : rule_issues
        info = CheckInfo.new(check_input, run.sources.info.context)
        issues = rule_issues.dup
        checks.each do |check|
          # An issue in a field the check reads holds back every target, so it is looked for once.
          next if check.reads.any? { |read| read_issues.any? { |issue| Paths.matches_steps?(issue.path, read) } }

          expand(input, check.steps, [], []).each do |target_path, target|
            next if rule_issues.any? { |issue| Paths.at_or_inside?(issue.path, target_path) }

            code = begin
              answer = check.callable.call(target, info)
              passes = check.kind == :refine ? answer == true : found?(answer)
              passes ? nil : (check.kind == :refine ? "refine" : "enum")
            rescue StandardError => error
              # A check that raises fails closed, and says why once per datafile.
              store.check_failed(@key, check.key, check.path, error)
              "refineError"
            end
            issues.concat(report_check(run, located, code, check, target_path)) if code
          end
        end
        Result.new(value, issues.freeze)
      end

      def valid?(value, context: nil)
        validate(value, context: context).valid?
      end

      # The value, or a ValidationError with the issues found.
      def parse(value, context: nil)
        result = validate(value, context: context)
        raise ValidationError.new(@key, result.issues) unless result.valid?

        value
      end

      # The handle for a field at a path, such as "address.city", "items[].name" or "labels.*".
      def field(path)
        handle(path) { Paths.parse(path) }
      end

      # The handle for one of an object's fields by its key, the same handle at
      # gives when the key reads as itself, and its own for a key such as "a.b",
      # "*" or "2024", which a path would read otherwise.
      def child(key)
        return field(key) if Paths.reads_as_key?(key)

        handle("\u0000#{key}") { [Paths::Step.new(:key, key, nil)] }
      end

      # The same handle with an input, such as the values a form has so far: its
      # members describe the rules with every mutation whose conditions match that
      # input, and the context, applied at every depth.
      def with_input(input, context: nil)
        Handle.new(@schemas, @key, @options, @steps, View.new(Values.plain(input), context, @steps.length))
      end

      # The fields, relative to this handle, that its mutations' and issues' conditions read.
      def reads
        derive(:reads, []) { Views.reads_of(describe(nil)&.first, store) }
      end

      # Its annotations, over those of a schema its field references.
      def annotations
        derive(:annotations, {}) { |node| Derived.annotations(node, store) }
      end

      # The keys of an object's fields, in its order.
      def field_keys
        derive(:field_keys, []) { |node| Derived.field_keys(node, store) }
      end

      # An object's fields' handles, in its order, or none for any other value.
      def fields
        field_keys.map { |field| child(field) }
      end

      # The HTML validation attributes its rules imply, with required from the object it sits in.
      def constraints
        derive(:constraints, Constraints.new) { |node, required| Derived.constraints(node, required, store) }
      end

      # An object's fields' constraints by dot path, such as "address.city".
      def field_constraints
        derive(:field_constraints, {}) { |node| Derived.field_constraints(node, store) }
      end

      # The choices the field allows, in the order its rules list them, empty when it lists none.
      def options
        derive(:options, []) { |node| Derived.options(node, store) }
      end

      # An object's fields' choices by dot path, for the fields that list some.
      def field_options
        derive(:field_options, {}) { |node| Derived.field_options(node, store) }
      end

      # The schema's own choice for a value, or nil.
      def option(value)
        value = Values.plain(value)
        options.find { |option| Values.same?(option.value, value) }
      end

      # What the rules say the field renders as, such as "text", "select" or "date-time", or nil for a oneOf of shapes.
      def render_as
        derive(:render_as, nil) { |node| Derived.render_as(node, store) }
      end

      # Whether an option source suggests choices for this field.
      def searchable?
        !source(:search).nil?
      end

      # Suggestions from the field's option source for a query, empty without a source that searches.
      def search(query, context: nil)
        source = source(:search)
        return [] unless source

        answer = source.search.call(query, CheckInfo.new(@view&.values, source_context(context)))
        raise ArgumentError, "The search of option source #{source.key.inspect} must return a list" unless answer.is_a?(Array)

        answer.map do |item|
          item = Values.plain(item)
          next SchemaOption.build(item, nil) unless item.is_a?(Hash)

          # A hash without a value, such as { id, name }, would vanish from the list unseen.
          raise ArgumentError, "The search of option source #{source.key.inspect} must return values, or hashes with a value" unless item.key?("value")

          SchemaOption.build(item["value"], item)
        end
      end

      # The choice for a value: the schema's own, or else the one the field's option source finds, or nil.
      def lookup(value, context: nil)
        own = option(value)
        return own if own

        source = source(:lookup)
        return nil unless source

        value = Values.plain(value)
        answer = source.lookup.call(value, CheckInfo.new(@view&.values, source_context(context)))
        return nil unless found?(answer)

        answer = Values.plain(answer)
        SchemaOption.build(value, answer.is_a?(Hash) ? answer : nil)
      end

      # Calls back when the datafile changes this handle's schema, until the returned lambda is called.
      def subscribe(&listener)
        version = store.version(@key)
        @schemas.send(:listen) do
          current = store.version(@key)
          next if current == version

          version = current
          listener.call
        end
      end

      def inspect
        "#<Featurevisor::Schemas::Handle #{@key}#{@path.empty? ? "" : " at #{@path}"}>"
      end

      private

      private :child, :field_keys

      def store
        @schemas.send(:store)
      end

      # Runs the block with a run in a read of the schema, so modules' before_evaluation sees
      # it and its conditions read the context they leave. A view's context comes first, with
      # one given to the call merged over it.
      def evaluated(given)
        store.read(@key, context_for(given)) do |context, match|
          yield new_run(context, match)
        end
      end

      def new_run(context, match)
        info = MessageInfo.new(-> { context })
        Engine::Run.new(@key, Messages::Sources.new(@form, @schemas.send(:messages), info), @schemas.send(:translate), match)
      end

      # Validates a value against the schema's rules in the schema's evaluation as an
      # answer, so modules see the validation through every phase and observers count it,
      # and answers from what comes back: "valid" drops the rules' issues, and an evaluation
      # that failed, or "invalid" with no issue to show, fails the value closed, since no
      # value can be shown to meet rules that could not be read. The schema is resolved once.
      def answered(given, value)
        run = nil
        located = nil
        context = context_for(given)
        evaluation = store.evaluate(@key, context) do |current, match|
          root = store.resolve(@key)
          run = new_run(current, match)
          located = apply_rules(value, run, root)
          validation_answer(run, root)
        end
        run ||= new_run(context || {}, NO_MATCH)
        reason = evaluation[:reason]
        if reason == "valid"
          run.issues.clear unless run.issues.empty?
        elsif reason == Featurevisor::EvaluationReason::ERROR || run.issues.empty?
          run.issues.clear
          located = nil
          # Worded as every other issue is, the translator included.
          Engine.report(run, Engine::Position.new([], Engine.lookup([], [])), "refineError", {})
          Engine.translate(run)
        end
        [run, located]
      end

      # What a validation of the schema's rules answers for modules: its reason, and each
      # issue by its path, its code and its mutation, never a value or a message.
      def validation_answer(run, root)
        node = root&.first
        return node ? valid_answer(node) : { reason: "schema_not_found", details: { valid: true, issues: NO_ISSUES }.freeze } unless run.failed

        issues = run.issues.map do |issue|
          if issue.mutation.nil?
            { path: issue.path, code: issue.code }.freeze
          else
            { path: issue.path, code: issue.code, mutation: issue.mutation.is_a?(String) ? -issue.mutation : issue.mutation }.freeze
          end
        end.freeze
        return { reason: "schema_not_found", details: { valid: false, issues: issues }.freeze } unless node

        hash = valid_answer(node)[:details][:hash]
        details = hash.nil? ? { valid: false, issues: issues } : { valid: false, hash: hash, issues: issues }
        { reason: "invalid", details: details.freeze }
      end

      # The answer of every valid validation of a node, made once and frozen through, so a
      # module cannot change it for later validations. A node without a hash has none.
      def valid_answer(node)
        cached = @valid_answer
        return cached.last if cached && cached.first.equal?(node)

        hash = node[:hash]
        details = if hash.is_a?(String)
                    { valid: true, hash: -hash, issues: NO_ISSUES }
                  else
                    { valid: true, issues: NO_ISSUES }
                  end
        answer = { reason: "valid", details: details.freeze }.freeze
        @valid_answer = [node, answer].freeze
        answer
      end

      # The context a call evaluates with: a view's, with one given to the call merged over it.
      def context_for(given)
        @view&.context ? @view.context.merge(given || {}) : given
      end

      # The context a source's function gets, read as a validation reads it.
      def source_context(given)
        store.read(@key, context_for(given)) { |context, _match| context }
      end

      # Where this handle's field sits in its schema, or nil when the datafile lacks
      # it. In a view, the fields around it read the view's values, with the value
      # being validated in the field's place. Its validator is the instance's, kept per node.
      def field_for(value, run, root)
        return nil unless root

        node, validate = root
        return [validate, node, Engine.lookup([], [])] if @steps.empty? && @view.nil?

        if @view.nil?
          # A field's place is kept until its schema changes, and its validator is the instance's.
          version = store.version(@key)
          cached = @mutex.synchronize { @located }
          return [store.compile(cached[1]), cached[1], cached[2]] if cached && cached.first == version

          field = Store.locate(store, node, @steps)
          return nil unless field

          cached = [version, field.node, Engine.lookup(field.mpath, field.scopes)]
          @mutex.synchronize { @located = cached }
          return [store.compile(field.node), field.node, cached[2]]
        end
        # A condition that fails stops the walk, so nothing words issues the caller never gets.
        walk = Store::Walk.new(Views.place(@view.values, @steps[@view.start..], value), @view.start,
                               Views.adjuster(run.match, store, true))
        field = Store.locate(store, node, @steps, [], [], walk)
        field && [store.compile(field.node), field.node, Engine.lookup(field.mpath, field.scopes)]
      end

      def apply_rules(value, run, root)
        located = field_for(value, run, root)
        if located
          located.first.call(value, run, Engine::Position.new([], located.last))
        else
          # A field the schema lacks is not a schema the datafile lacks.
          store.report_missing(@key) unless store.entry(@key)
          params = { schema: @key }
          params[:field] = @path unless @steps.empty?
          Engine.report(run, Engine::Position.new([], Engine.lookup([], [])), "schemaNotFound", params)
        end
        # Last, once mutations have named their issues.
        Engine.translate(run)
        located
      end

      def root_view?
        !@steps.empty? && @view && @view.start.zero?
      end

      # Whether a source's step covers a handle's: [] every index, * every key.
      def covers?(step, own)
        case step.kind
        when :items then %i[items index].include?(own.kind)
        when :values then %i[values key].include?(own.kind)
        when :key then own.kind == :key && own.key == step.key
        else own.kind == :index && own.index == step.index
        end
      end

      # The checks in code this handle runs, its sources' lookups first, then its refinements, its own or a field's share.
      def checks
        result = []
        add = lambda do |key, message, kind, path, reads, callable|
          owner_steps = Paths.parse(path)
          parsed_reads = (reads || []).map { |read| Paths.parse(read) }
          next result << Check.new(key, message, kind, owner_steps, parsed_reads, callable, path.to_s) if @steps.empty?
          # A field's handle carries the checks at or inside it. One that reads other
          # fields needs the whole input, which only a view from the schema's root holds.
          next if (!parsed_reads.empty? && !root_view?) || owner_steps.length < @steps.length
          next unless @steps.each_with_index.all? { |own, index| covers?(owner_steps[index], own) }

          result << Check.new(key, message, kind, owner_steps[@steps.length..], parsed_reads, callable, path.to_s)
        end
        (@options[:option_sources] || []).each do |source|
          add.call(source.key, source.message, :lookup, source.path, source.reads, source.lookup) if source.lookup
        end
        (@options[:refine] || []).each do |refinement|
          add.call(refinement.key, refinement.message, :refine, refinement.path, refinement.reads, refinement.check)
        end
        result
      end

      # The concrete paths a check's steps reach in a value, with the value at each.
      def expand(value, steps, path, found)
        return found << [path, value] if steps.empty?

        step = steps.first
        rest = steps[1..]
        case step.kind
        when :items then value.each_with_index { |item, index| expand(item, rest, path + [index], found) } if value.is_a?(Array)
        when :values then value.each { |key, item| expand(item, rest, path + [key], found) } if value.is_a?(Hash)
        when :index then expand(value[step.index], rest, path + [step.index], found) if value.is_a?(Array) && step.index < value.length
        else expand(value[step.key], rest, path + [step.key], found) if value.is_a?(Hash) && value.key?(step.key)
        end
        found
      end

      # Whether a lookup found a choice: anything but nil and false.
      def found?(answer)
        !answer.nil? && answer != false
      end

      def root_rule_issues(input, given)
        root = store.resolve(@key)
        return [] unless root

        evaluated(given) do |run|
          run.translate = nil
          root.last.call(input, run, Engine::Position.new([], Engine.lookup([], [])))
          run.issues
        end
      end

      def report_check(run, located, code, check, path)
        _validate, node, found = located
        field = Store.locate(store, node, Paths.steps_of(path), found.mpath, found.scopes)
        lookup = field ? Engine.lookup(field.mpath, field.scopes, Engine.title_of(field.node, store)) : Engine.lookup(found.mpath + path.map(&:to_s), found.scopes)
        params = check.kind == :refine ? { refine: check.key } : { optionSource: check.key }
        reporting = Engine::Run.new(run.schema, run.sources, run.translate, run.match)
        Engine.report(reporting, Engine::Position.new(path, lookup), code, params, code == "refineError" ? nil : check.message)
        Engine.translate(reporting)
        reporting.issues
      end

      def source(function)
        (@options[:option_sources] || []).find do |source|
          next false unless source.public_send(function)

          steps = Paths.parse(source.path)
          exact = steps.length == @steps.length
          holder = steps.length == @steps.length + 1 && steps[@steps.length].kind == :items
          (exact || holder) && @steps.each_with_index.all? { |own, index| covers?(steps[index], own) }
        end
      end

      def handle(id)
        @mutex.synchronize do
          @handles[id] ||= Handle.new(@schemas, @key, @options, @steps + yield, @view)
        end
      end

      def describe(view)
        root = store.resolve(@key)
        return nil unless root

        unless view
          field = Store.locate(store, root.first, @steps)
          return field && [field.node, field.required]
        end
        # A view's mutations match in a read of the schema, with the view's context.
        store.read(@key, view.context) do |_context, match|
          adjust = Views.adjuster(match, store)
          field = Store.locate(store, root.first, @steps, [], [], Store::Walk.new(view.values, view.start, adjust))
          field && [Views.resolve_tree(field.node, field.value, adjust, store), field.required]
        end
      end

      # What a member derives from the node, kept until the datafile changes. A view's is kept until the
      # context or the sticky values change too, since its mutations' conditions read them.
      def derive(kind, otherwise)
        return otherwise unless store.entry(@key)

        version = store.version(@key)
        revision = store.api[:get_revision].call
        context = @view && store.context_version
        memo = nil
        cached = @mutex.synchronize do
          unless @memo && @memo[:version] == version && @memo[:revision] == revision && @memo[:context] == context
            @memo = { version: version, revision: revision, context: context, made: {} }
          end
          memo = @memo
          memo[:made].key?(kind) ? [memo[:made][kind]] : nil
        end
        return cached.first if cached

        described = describe(@view)
        made = yield(described&.first, described ? described.last : false)
        @mutex.synchronize { memo[:made][kind] = made if @memo.equal?(memo) }
        made
      end
    end
  end
end
