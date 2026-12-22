# frozen_string_literal: true

module Featurevisor
  module Schemas
    # A schema's handle, or a field's. Everything it does reads the current
    # datafile when it is used, so one handle stays right for the life of an
    # application, and handles are safe to share between threads.
    class Handle
      # A view's input and context, from which step of the handle it was made on they sit, and what every
      # handle of the view shares until the datafile or the context changes.
      class View
        attr_reader :values, :context, :start

        def initialize(values, context, start)
          @values = values
          @context = context
          @start = start
          @shared = nil
          @mutex = Mutex.new
        end

        # Whether its values call for a thread of their own, worked out once.
        def deep?
          @deep = Values.deep?(@values) if @deep.nil?
          @deep
        end

        # What every handle of the view shares, made again once the datafile or the context has changed.
        def shared(entry, changes, edition)
          # Read without the lock, as what a handle keeps is: a hit costs a comparison.
          held = @shared
          return held if held && held.entry.equal?(entry) && held.version == changes && held.edition == edition

          @mutex.synchronize do
            @shared = Shared.new(entry, changes, {}.compare_by_identity, nil, edition, nil) unless @shared && @shared.entry.equal?(entry) && @shared.version == changes && @shared.edition == edition
            @shared
          end
        end
      end

      # The values of a view as the rules read them, once a handle has asked, and the matches of mutations kept per node and value.
      Shared = Struct.new(:entry, :version, :adjusted, :read, :edition, :judged)
      # Where a field sits, and how its value is read there: its validator, node, message lookup, whether the
      # object around it requires it and which key brings it, the object around it, whether it or one it sits
      # in is excluded, the value as the rules read it, and the whole input as they read it.
      Located = Struct.new(:validate, :node, :lookup, :required, :dependent_on, :around, :excluded, :value, :input, :whole)
      # A view's whole input, with a field's value in its place, and where the field sits in it.
      Whole = Struct.new(:validate, :value, :lookup, :inside, :judged)
      # What validating the fields of a view needs of its own values, worked out once while each field is validated
      # with the value the view holds for it, as a form's are, and kept for the context the rules were answered
      # with: the values as validating reads them, and where the issue entries report in them, once a field asks.
      Judged = Struct.new(:context, :values, :entries)
      # What a handle describes: its node, in a view resolved, and where its field stands.
      Described = Struct.new(:node, :required, :excluded, :value, :read_only)
      Check = Struct.new(:key, :message, :kind, :steps, :reads, :callable, :path)
      # The paths of a check in code or an option source: the field it is on and what it reads, and that field as
      # reads_of writes it, with its steps. heads holds the key each of its paths starts with, or is nil where one
      # starts otherwise.
      CheckPaths = Struct.new(:steps, :reads, :target, :heads)
      # Shared by every valid answer, which has no issues to list.
      NO_ISSUES = [].freeze
      NO_DEPENDENTS = [].freeze
      # The matcher of a run whose evaluation failed before its block ran, which no condition reaches.
      NO_MATCH = ->(_conditions, _reader) { false }
      NO_READ = ->(_source) { Values::ABSENT }
      NO_PROGRESS = Progress.new([].freeze, [].freeze).freeze
      # How often defaults are read again under what they gave. Two that depend on each other never settle.
      MAX_STARTING_ROUNDS = 10
      # How many field handles a handle keeps for the paths asked of it.
      MAX_FIELD_HANDLES = 1024
      # How many lists of dependents a handle keeps, since each row a path names can have its own.
      MAX_DEPENDENT_LISTS = 10_000
      ABSENT = Values::ABSENT
      MISS = Object.new.freeze
      ROOT = Engine.lookup([], []).freeze
      private_constant :NO_ISSUES, :NO_DEPENDENTS, :NO_MATCH, :NO_READ, :NO_PROGRESS, :MISS, :ROOT, :MAX_STARTING_ROUNDS, :MAX_FIELD_HANDLES, :MAX_DEPENDENT_LISTS, :CheckPaths, :View, :Shared, :Located, :Described, :Whole, :Judged

      # The schema's key, such as "signUp".
      attr_reader :key
      # The field's path in its schema, such as "address.city" or "items[].name", or empty for the schema, made
      # when first read, since a view's field handles are made again for every new input.
      def path
        @path ||= Paths.format_steps(@steps)
      end

      # form is the messages by field the handle this one comes from has made, which every field handle shares.
      def initialize(schemas, key, options = nil, steps = [], view = nil, form = nil)
        @schemas = schemas
        @store = schemas.send(:store)
        @key = key
        @options = options || {}
        @form = form || Messages.form_messages(@options[:messages])
        @steps = steps
        @path = nil
        @checks = nil
        @check_paths = nil
        @view = view
        @mutex = Mutex.new
        @handles = {}
        @memo = nil
        # The schema's node and its valid answer, made once per node and shared, frozen.
        @valid_answer = nil
      end

      # Its own key in the object it sits in, such as "city", or empty for the schema itself.
      def name
        @steps.empty? ? "" : @steps.last.part
      end

      # Validates a value: hashes with string or symbol keys, arrays and primitives, or a Struct. Checks in
      # code run in order, after the rules. The result's value is the value as the rules read it, which is
      # the value given when they read it as it is, and the value given when it has issues.
      def validate(value, context: nil)
        as_given = Values.plain?(value)
        # A plain value for a schema's own handle, the usual case, has nothing to look at.
        if (!as_given || @view || !@steps.empty?) && Values.needs_stack?(as_given ? nil : value, @steps, @view)
          return Values.on_full_stack { validate(value, context: context) }
        end

        input = as_given ? value : Values.plain(value)
        # The rules run in the schema's evaluation, and checks in code after it.
        run, located, read = answered(context, input)
        checks = located ? self.checks : []
        return result_of(value, input, read, run.issues) if checks.empty?

        rule_issues = run.issues.dup
        # In a view from the root, a field's checks see the whole input with the value in its place,
        # as they would validating the schema, and the issues of the fields they read hold them back.
        whole = root_view?
        check_input = located.input
        read_issues = nil
        refused = Paths::Tree.new
        rule_issues.each { |issue| refused.add(issue.path) }
        info = CheckInfo.new(check_input, run.sources.info.context)
        issues = rule_issues.dup
        # The checks that reach one place run in order and stop at the first that fails.
        stopped = {}
        checks.each do |check|
          # An issue in a field the check reads holds back every target, so it is looked for once.
          unless check.reads.empty?
            read_issues ||= whole ? root_rule_issues(check_input, context) : rule_issues
            next if check.reads.any? { |read_path| read_issues.any? { |issue| Paths.matches_steps?(issue.path, read_path) } }
          end

          # A check sees what the rules do, so none runs for a field that is excluded or blank.
          (located.excluded ? [] : expand(located.value, check.steps, [], [])).each do |target_path, target|
            next if stopped[target_path] || refused.reaches?(target_path)
            # A check runs only for a field the value's rules have now, so none runs in a variant the context does
            # not offer, as none runs behind a rule issue.
            next unless check_applies?(run, located, target_path)

            given = nil
            code = begin
              answer = check.callable.call(target, info)
              passes = check.kind == :refine ? answer == true : found?(answer)
              # A refinement fails with false, or with a hash whose params join its issue's and fill its message.
              given = answer[:params] || answer["params"] if check.kind == :refine && answer.is_a?(Hash)
              # An issue's params hold JSON values only, so every SDK and a server's response can carry them.
              stray = given.nil? ? nil : Values.not_json(given)
              raise ArgumentError, %(Check "#{check.key}" gave params that hold more than JSON values, at #{stray}.) if stray
              passes ? nil : (check.kind == :refine ? "refine" : "enum")
            rescue StandardError => error
              # A check that raises fails closed, and says why once per datafile.
              store.check_failed(@key, check.key, check.path, error)
              "refineError"
            end
            next unless code

            stopped[target_path] = true
            issues.concat(report_check(run, located, code, check, target_path, given.is_a?(Hash) ? given : nil))
          end
        end
        result_of(value, input, read, issues)
      end

      # Whether validate finds no issue.
      def valid?(value, context: nil)
        validate(value, context: context).valid?
      end

      # The value as the rules read it, or a Error with the issues found.
      def parse(value, context: nil)
        result = validate(value, context: context)
        raise Error.new(@key, result.issues) unless result.valid?

        result.value
      end

      # The handle for a field at a path, such as "address.city", "items[].name" or "labels.*".
      def field(path)
        # A whole number is a row's index.
        path = path.to_s
        handle(path) { Paths.parse(path) }
      end

      # The same handle with an input, such as the values a form has so far: its members describe the rules
      # with every mutation whose conditions match that input, and the context, applied at every depth.
      def with_input(input, context: nil)
        return Values.on_full_stack { with_input(input, context: context) } if Values.needs_stack?(input, @steps, @view)

        # A view made from a view keeps its context, under what this one is given.
        merged = @view&.context ? @view.context.merge(context || {}) : context
        plain = Values.plain(input)
        if @view
          # A field's handle from a view, whose path names one place in its input, keeps the whole input and puts the
          # new value at the field, so the mutations of the objects around it still read the rest.
          inside = @steps[@view.start..]
          if !inside.empty? && inside.all? { |step| %i[key index].include?(step.kind) } && !Views.beyond?(@view.values, inside)
            return Handle.new(@schemas, @key, @options, @steps, View.new(Views.place(@view.values, inside, plain), merged, @view.start), @form)
          end
        end
        Handle.new(@schemas, @key, @options, @steps, View.new(plain, merged, @steps.length), @form)
      end

      # The fields, relative to this handle, that its mutations' and issues' conditions read.
      def reads
        derive(:reads, [], false) do
          own = Views.reads_of(written, store)
          # On the schema's handle, what its checks in code and option sources say they read joins them.
          checked = check_paths.flat_map { |check| check.reads.map { |read| Views.canonical_read(read) } }
          extra = checked.uniq.reject { |read| own.include?(read) }
          (own + extra).freeze
        end
      end

      # The hash the build wrote for the schema, which names the rules that answer, or nil when the datafile
      # has no such schema. A field's handle gives its schema's. Named so because Object#hash is a number.
      def schema_hash
        store.entry(@key)&.[](:hash)
      end

      # Text that changes whenever the same value could validate otherwise: with the schema's hash, and with
      # the context or the sticky values when its keywords or conditions read anything but the value.
      def version
        found = store.contextual_version(@key, @view&.context)
        found.is_a?(String) ? found : store.api[:get_revision].call.to_s
      end

      # The fields, relative to this handle, whose rules read the field at path, so a form validates them
      # again when it changes: where a mutation's or an issue entry's conditions read it, the fields that
      # mutation changes and the field that entry reports at, matching now or not. A field told of what is
      # inside it, such as a list whose items may not repeat, is one of what is inside. A row's path, such as
      # items.2.room, gives that row's fields, items.2.price, and a key of an open object that key's.
      def dependents(path)
        # No form holds a field so deep, so a path a request makes up costs nothing.
        own = Paths.parse(path)
        return NO_DEPENDENTS if own.length > Paths::MAX_STEPS

        known = derive(:dependents, nil, false) { Views.dependents_of(written, store) }
        general = Store.with_open_keys(own, written, store)
        read = Views.canonical_read(general)
        found = known ? named(known, known.index, own, general, read) : {}
        list = found.keys
        add_checked(list, known, found, own, general, read)
        # The same frozen list while it says the same, so it works as a memoized field's prop.
        @dependents_lists ||= {}
        @dependents_lists.clear if @dependents_lists.size >= MAX_DEPENDENT_LISTS
        @dependents_lists[list] ||= list.freeze
      end

      # Every field required now, relative to this handle, under the mutations that match its input and
      # context, inside the objects and rows the input holds, by dots with each row's index, and those of them
      # without a value. It describes, and validates nothing. Without an input, the fields the value itself
      # requires, all missing.
      def progress
        derive(:progress, NO_PROGRESS, false) do
          root = store.resolve(@key)
          next NO_PROGRESS unless root

          # What a view shares is labelled before the read starts, so a context set during it is never taken for older.
          shared = @view ? shared_of(@view) : nil
          store.read(@key, @view&.context) do |_context, match, read|
            matching = Views.adjuster(match, store)
            adjust = @view ? Views.adjust_once(matching, shared.adjusted) : matching
            walk = @view ? Store::Walk.new(values_of(@view, root.first, adjust, shared), @view.start, adjust, false) : nil
            field = Store.locate(store, root.first, @steps, nil, walk)
            next NO_PROGRESS unless field

            found = Views.progress_of(field.node, @view ? field.value : {}, adjust, store, read)
            Progress.new(found.required.freeze, found.missing.freeze).freeze
          end
        end
      end

      # Whether the field does not apply now, itself or with one it sits in: not judged, and not sent.
      def excluded?
        derive(:excluded, false) { |_node, _required, described| described ? described.excluded : false } == true
      end

      # In a view, its input as the rules read it: without what is excluded or blank, with text trimmed where
      # rules say. A field's is its part of that, or nil for one that is not there.
      def payload
        found = derive(:payload, nil) { |_node, _required, described| described&.value }
        found.equal?(ABSENT) ? nil : found
      end

      # The values a form starts with: what a saved record holds, then each field's default for the keys it
      # lacks. A default can follow what another field starts with, as its mutation says, so they are read
      # again under the values they gave until they give the same.
      def starting_values(saved = nil, context: nil)
        # Nothing says which of a record's keys are the schema's before a datafile has it.
        return {} unless store.entry(@key)
        return Values.on_full_stack { starting_values(saved, context: context) } if Values.needs_stack?(saved, @steps, @view)

        above = path.empty? ? [@key] : []
        saved = ABSENT if saved.nil?
        start = ->(values) { with_input(values, context: context).start(saved, above) }
        values = start.call(saved)
        (MAX_STARTING_ROUNDS - 1).times do
          following = start.call(values)
          break if following.equal?(values) || Values.same?(following, values)

          values = following
        end
        values.equal?(ABSENT) ? (render_as == "object" ? {} : nil) : values
      end

      # Its annotations, over those of a schema its field references.
      def annotations
        derive(:annotations, {}) do |node, _required, described|
          own = Derived.annotations(node, store)
          # An object it sits in being read only makes it read only too.
          described&.read_only && own[:readOnly] != true ? own.merge(readOnly: true).freeze : own
        end
      end

      # An object's fields' handles, in its order, or none for any other value.
      def fields
        field_keys.map { |field| child(field) }
      end

      # The HTML validation attributes its rules imply, with required from the object it sits in.
      def constraints
        derive(:constraints, FieldConstraints.new) { |node, required| Derived.constraints(node, required, store) }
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

      # What the rules say the field renders as, such as "text", "select" or "date", or nil for a oneOf of shapes.
      def render_as
        derive(:render_as, nil) { |node| Derived.render_as(node, store) }
      end

      # A value read from what a browser posts, by the types of the fields it fills, as validate takes it:
      # a hash of names to lists of texts, as CGI.parse gives, or a list of name and text pairs, as
      # URI.decode_www_form gives, which keeps the order they were posted in.
      def from_form_data(data, context: nil)
        entries = FormData.entries_of(data)
        # A name is a path, so a long one reads as deep a value.
        long = entries.any? { |name, _| name.count(".") > Values::ON_STACK_DEPTH }
        return Values.on_full_stack { from_form_data(data, context: context) } if Values.needs_stack?(nil, @steps, @view, long)
        # It starts from no input at its own place, whatever a view holds there, so a body reads the same however it
        # is reached. Around a field of a view, the view's input stays.
        value, rows = with_input(ABSENT, context: context).read_form(entries)
        # Mutations can bring fields a form posts, such as a variant for business accounts, and the variant a value
        # chooses says how a field several share reads, so it is read again under a view of what it read, until a
        # reading comes back. Readings that go round stop at the first one seen again.
        return value unless store.reads_form_again?(@key)

        seen = [Values.text_of(value)]
        (MAX_STARTING_ROUNDS - 1).times do
          value, rows = with_input(value, context: context).read_form(entries, rows)
          text = Values.text_of(value)
          break if seen.include?(text)

          seen << text
        end
        value
      end

      # Whether an option source suggests choices for this field.
      def can_search?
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
          next Option.build(item, nil) unless item.is_a?(Hash)

          # A hash without a value, such as { id, name }, would vanish from the list unseen.
          raise ArgumentError, "The search of option source #{source.key.inspect} must return values, or hashes with a value" unless item.key?("value")

          Option.build(item["value"], item)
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
        Option.build(value, answer.is_a?(Hash) ? answer : nil)
      end

      # Calls back when the datafile changes this handle's schema, until the returned lambda is called.
      def subscribe(&listener)
        version = self.version
        # It follows version, so a context or a sticky value its rules read is heard as well as a datafile.
        @schemas.send(:listen, %w[datafile_set context_set sticky_features_set sticky_variables_set]) do
          current = self.version
          next if current == version

          version = current
          listener.call
        end
      end

      def inspect
        "#<Featurevisor::Schemas::Handle #{@key}#{path.empty? ? "" : " at #{path}"}>"
      end

      protected

      # What a form posted, read in this handle's view, whose input is the last reading: each name is found as
      # validating walks to it, under the mutations that match the last reading and the context, in the variant it
      # chooses. rows says where the last reading's rows sit. Gives the value and where its rows sit.
      def read_form(entries, rows = nil)
        root = store.resolve(@key)
        return [{}, nil] unless root

        shared = shared_of(@view)
        store.read(@key, @view.context) do |_context, match, read|
          adjust = Views.adjust_once(Views.adjuster(match, store), shared.adjusted)
          field = Store.locate(store, root.first, @steps, nil, Store::Walk.new(values_of(@view, root.first, adjust, shared), @view.start, adjust, false))
          next [{}, nil] unless field

          FormData.read_entries(field.node, entries, store, Store::Walk.new(field.value, 0, adjust, false), rows, store.reads_values?(@key) ? read : nil)
        end
      end

      # What this field starts with, from its saved value or its default, or ABSENT for neither. above holds
      # the schemas it sits in, by key. One that comes back to itself, such as a tree, starts one level deep
      # where nothing is saved, with what a default written in it holds left as it is, and goes no deeper than
      # validating does where it is saved.
      def start(saved, above, written = false, optional = false)
        references = derive(:references, []) { |node| Views.references_of(node, store) }
        return saved if (written || saved.equal?(ABSENT)) && references.any? { |reference| above.include?(reference) }
        return saved if above.length >= Engine::MAX_REFERENCE_DEPTH

        above += references
        default = annotations.key?(:default) ? Values.copy(annotations[:default]) : ABSENT
        given = saved.equal?(ABSENT) ? default : saved
        written ||= saved.equal?(ABSENT)
        # Saved as nothing, which a form shows as an empty input, and never as the default.
        return ABSENT if given.nil?

        kind = render_as
        if kind == "list" && given.is_a?(Array)
          # A schema without mutations, variants or reads describes every row alike, so one handle starts them all.
          alike = store.plain?(@key) ? field("[]") : nil
          return given.each_with_index.map { |row, index| row.nil? ? row : (alike || field(index.to_s)).start(row, above, written) }
        end
        return given if kind != "object" || (!given.equal?(ABSENT) && !given.is_a?(Hash))

        values = {}
        # An object nothing was saved for starts only where the object around it requires it.
        constraints = field_constraints
        keep = lambda do |name, value, listed = true|
          required = !listed || constraints[name]&.required
          field = child(name)
          # An optional object saved with no value once read, as a form keeps an untouched group, starts as one
          # nothing was saved for, as validating reads it as absent.
          saved = !required && field.reads_as_nothing?(value) ? ABSENT : value
          own = saved.nil? ? ABSENT : field.start(saved, above, written, !required)
          values[name] = own unless own.equal?(ABSENT)
        end
        names = field_keys
        names.each { |name| keep.call(name, given.is_a?(Hash) ? given.fetch(name, ABSENT) : ABSENT) }
        # Any other key is one the schema allows, or one it would refuse the whole form for. Somebody added it, so it
        # stays whatever it holds.
        if given.is_a?(Hash) && derive(:open, false) { |node| Derived.allows_other_keys?(node, store) }
          given.each { |name, value| keep.call(name, value, false) unless names.include?(name) }
        end
        given.is_a?(Hash) || (!optional && !values.empty?) ? values : ABSENT
      end

      # Whether a saved value is an object that holds no value, as an untouched group does: empty, or with every
      # value blank as reading reads it. An excluded field's value is a value, since it starts with it for when it applies.
      def reads_as_nothing?(saved)
        return false unless saved.is_a?(Hash)
        return true if saved.empty?
        return false unless store.reads_input?(@key)

        node = derive(:node, nil) { |described_node, _required, _described| described_node }
        return false unless node

        read = Reading.new(->(each, _value) { each }, store, true).read(node, Values.plain(saved))
        read.is_a?(Hash) && read.empty?
      end

      # The handle for one of an object's fields by its key, the same handle at gives when the key reads as
      # itself, and its own for a key such as "a.b", "*" or "2024", which a path would read otherwise.
      def child(key)
        return field(key) if Paths.reads_as_key?(key)

        handle("\u0000#{key}") { [Paths::Step.new(:key, key, nil)] }
      end

      private

      # The keys of an object's fields, in its order.
      def field_keys
        derive(:field_keys, []) { |node| Derived.field_keys(node, store) }
      end

      attr_reader :store

      def result_of(value, input, read, issues)
        return Result.new(value, issues.freeze) unless issues.empty?

        # What the rules read as it was is the value as given, and what they changed is what they made.
        Result.new(read.equal?(input) ? value : (read.equal?(ABSENT) ? nil : read), NO_ISSUES)
      end

      # Runs the block with a run in a read of the schema, so modules' before_evaluation sees
      # it and its conditions read the context they leave. A view's context comes first, with
      # one given to the call merged over it.
      def evaluated(given)
        store.read(@key, context_for(given)) do |context, match, read|
          yield new_run(context, match, read, true)
        end
      end

      # context is the context a message function reads, or with lazy a function that gives it, made only if one does.
      def new_run(context, match, read, lazy = false)
        info = MessageInfo.new(lazy ? context : -> { context })
        matches = []
        reading = store.reads_input?(@key) ? Reading.new(Views.adjuster(match, store, true, matches), store) : nil
        Engine::Run.new(@key, Messages::Sources.new(@form, @schemas.send(:messages), info), @schemas.send(:translate), match, read,
                        reading: reading, matches: matches)
      end

      # Validates a value against the schema's rules in the schema's evaluation as an answer, so modules see
      # the validation through every phase and observers count it, and answers from what comes back: "valid"
      # drops the rules' issues, and an evaluation that failed, or "invalid" with no issue to show, fails the
      # value closed, since no value can be shown to meet rules that could not be read. The schema is resolved
      # once. read is the value as the rules judged it, which is what a valid one answers with.
      def answered(given, value)
        run = nil
        located = nil
        read = value
        context = context_for(given)
        evaluation = store.evaluate(@key, context) do |current, match, source|
          root = store.resolve(@key)
          run = new_run(current, match, source, true)
          begin
            located = apply_rules(value, run, root)
            read = run.reading.settled(located.node, located.value) if located && run.reading
          rescue SystemStackError => error
            # A schema's references can follow a value further than a stack holds, so what does not fit fails
            # closed rather than stopping the application.
            located = nil
            run.issues.clear
            store.stack_too_deep(run.schema, error)
            Engine.report(run, Engine::Position.new([], Engine.lookup([], [])), "refineError", {})
            Engine.translate(run)
          end
          validation_answer(run, root)
        end
        run ||= new_run(-> { context || {} }, NO_MATCH, NO_READ, true)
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
        [run, located, read]
      end

      # What a validation of the schema's rules answers for modules: its reason, and each
      # issue by its path, its code and its mutation, never a value or a message.
      def validation_answer(run, root)
        node = root&.first
        return node ? valid_answer(node) : { reason: "schema_not_found", details: { valid: true, issues: NO_ISSUES }.freeze } unless run.failed

        issues = run.issues.map do |issue|
          item = { path: issue.path, code: issue.code }
          # An entry's key tells apart entries that report at one path. It is authored text, never a value.
          item[:refine] = issue.params[:refine] if issue.code == "refine" && issue.params[:refine].is_a?(String)
          item[:mutation] = issue.mutation unless issue.mutation.nil?
          item.freeze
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
        store.read(@key, context_for(given)) { |context, _match, _read| context.call }
      end

      # A value read outside a view: as a field, which can be absent, or as a schema's own value or a list's item.
      def read_alone(node, value, reading)
        last = @steps.last
        return reading.read(node, value) if last.nil? || %i[index items].include?(last.kind)

        Values.child_of(reading.read({ properties: { field: node } }, { "field" => value }), "field")
      end

      # How a handle outside a view walks: with the mutations whose conditions read no input, answered by match in
      # the schema's evaluation, or with those that always apply where nothing answers. Nil for a schema with neither.
      def plain_walk(match = nil, fail_closed = false, memo = nil)
        if match && store.context_mutates?(@key)
          only_context = ->(conditions, reader) { !Engine.reads_input?(conditions) && match.call(conditions, reader) }
          return Store::Walk.new(ABSENT, 0, Views.adjuster(only_context, store, fail_closed, memo), true)
        end
        store.always_changes?(@key) ? Store::Walk.new(ABSENT, 0, Views.always(store), true) : nil
      end

      # A view's values as the rules read them, from the handle with_input was called on.
      def read_view(root, values, reading)
        return values unless reading

        from = @view.start
        start = from.zero? ? Struct.new(:node).new(root) : Store.locate(store, root, @steps[0, from])
        start ? reading.read(start.node, values) : values
      end

      # Where this handle's field sits in its schema, or nil when the datafile lacks it. In a view, the fields
      # around it read the view's values, with the value being validated in the field's place.
      def locate_field(value, run, root)
        return nil unless root

        reading = run.reading
        # A schema's own value, outside a view and with nothing that always applies, is the node itself.
        if @steps.empty? && @view.nil? && reading.nil? && !store.always_changes?(@key)
          return Located.new(root.last, root.first, ROOT, false, nil, nil, false, value, value)
        end

        inside = @view ? @steps[@view.start..] : []
        # A row far past the end of its list, as a request can name, is judged alone rather than placed.
        placeable = @view && !Views.beyond?(@view.values, inside)
        given = placeable ? Views.place(@view.values, inside, value) : @view&.values
        holds_entries = placeable && store.holds_entries?(@key)
        # Reading the input and judging its entries cost as much as the whole form, so the fields that hold the
        # view's values share them. A field's own object is handed on to the caller, which can change it, so it
        # is read for itself.
        if @view && (reading || holds_entries) && given.equal?(@view.values) && !value.is_a?(Hash) && !value.is_a?(Array)
          judged = judged_of(run.sources.info.context, root.first, reading)
        end
        values = judged ? judged.values : @view && read_view(root.first, given, reading)
        walk = @view ? Store::Walk.new(values, @view.start, Views.adjuster(run.match, store, true, run.matches), false) : plain_walk(run.match, true, run.matches)
        field = Store.locate(store, root.first, @steps, nil, walk)
        return nil unless field

        node = field.node
        # A path that names one place in a view has been read there. Any other is read alone.
        placed = placeable && inside.all? { |step| %i[key index].include?(step.kind) }
        read = reading.nil? ? value : (placed ? field.value : read_alone(node, value, reading))
        # The entries of the objects around a field judge the view's whole input, as validating it would.
        whole = nil
        if placed && !inside.empty? && holds_entries
          start = @view.start.zero? ? Struct.new(:node, :mpath, :scopes).new(root.first, [], []) : Store.locate(store, root.first, @steps[0, @view.start])
          if start
            whole = Whole.new(store.compile(start.node), values, Engine.lookup(start.mpath, start.scopes),
                              inside.map { |step| step.kind == :index ? step.index : step.key }, judged)
          end
        end
        # An optional object the input does not hold, or that holds no values once read, asks for none of
        # its fields, as validating the whole input does not.
        required = field.required && !(placed && inside.length > 1 && field.around.equal?(ABSENT))
        Located.new(store.compile(node), node, Engine.lookup(field.mpath, field.scopes, nil, nil, list_title_of(root.first, @steps, walk),
                                                          open_key_of(@steps, field.mpath)), required, field.dependent_on,
                    field.around, field.excluded, read, root_view? ? values : read, whole)
      end

      # The title an item without one of its own takes: its list's, or the nearest list's with one where lists nest.
      def list_title_of(node, steps, walk, start = nil)
        # Each try walks the path again, so a path longer than any form holds, such as a request makes up, takes none.
        return nil if steps.length > Paths::MAX_STEPS

        (steps.length - 1).downto(0) do |length|
          break unless %i[index items].include?(steps[length].kind)

          list = Store.locate(store, node, steps[0, length], start, walk)
          title = list && Engine.title_of(list.node, store)
          return title if title
        end
        nil
      end

      # The key of the open object's value that steps lead to, which its issues carry, and nil elsewhere.
      def open_key_of(steps, mpath)
        steps.last.key if steps.last&.kind == :key && mpath.last == "*"
      end

      def apply_rules(value, run, root)
        located = locate_field(value, run, root)
        if located.nil?
          # A field the schema lacks is not a schema the datafile lacks.
          store.report_missing(@key) unless store.entry(@key)
          params = { schema: @key }
          params[:field] = path unless @steps.empty?
          Engine.report(run, Engine::Position.new([], Engine.lookup([], [])), "schemaNotFound", params)
        elsif located.excluded
          # Whatever it holds, what does not apply is not judged.
        elsif located.value.equal?(ABSENT) && !@steps.empty?
          # A field validated alone, as form libraries' field validators do, is absent, and fails only if required.
          if located.required
            # A key an open object requires is worded by its own key, as validating the whole value words it, while
            # its value's rules are worded by "*".
            mpath = located.lookup.mpath
            open_key = open_key_of(@steps, mpath)
            missing = open_key ? Engine.missing_field([], mpath[0...-1] + [open_key], located.lookup.scopes, nil, store) :
                                 Engine.missing_field([], mpath, located.lookup.scopes, located.node, store)
            Engine.report(run, missing, "required", Engine.missing_params(name, located.dependent_on))
          end
        else
          located.validate.call(located.value, run, Engine::Position.new([], located.lookup, located.around))
        end
        entries_around(located.whole, run) if located && !located.excluded && located.whole
        # Last, once mutations have named their issues.
        Engine.translate(run)
        located
      end

      # The issues a field's own node cannot report: those the entries of the objects around it report about the
      # field, or a field inside it, judged on the view's whole input. Their paths start at the field, as its own do.
      def entries_around(whole, run)
        own = -> { Engine::Run.new(run.schema, run.sources, run.translate, run.match, run.read, reading: run.reading, matches: run.matches) }
        # Every field of a form asks for the same input, so where its entries report is found once, and only the
        # fields they report about word them.
        judged = whole.judged
        if judged
          unless (entries = judged.entries)
            entries = Paths::Tree.new
            noting = own.call
            noting.entries = entries
            whole.validate.call(whole.value, noting, Engine::Position.new([], whole.lookup))
            judged.entries = entries
          end
          return unless entries.reaches?(whole.inside)
        end
        around = own.call
        around.entries_above = whole.inside.length
        whole.validate.call(whole.value, around, Engine::Position.new([], whole.lookup))
        around.issues.each do |issue|
          next unless issue.code == "refine" && Paths.at_or_inside?(issue.path, whole.inside)

          run.issues << Issue.new(issue.message, issue.path[whole.inside.length..].freeze, issue.code, issue.params, issue.schema, issue.mutation)
          run.failed = true
        end
      end

      # What a view keeps of its own values for validating, made again when a module gives another context.
      def judged_of(context, root, reading)
        return nil unless context.is_a?(Hash)

        shared = shared_of(@view)
        judged = shared.judged
        return judged if judged && same_values?(judged.context, context)

        shared.judged = Judged.new(context.dup, read_view(root, @view.values, reading))
      end

      # Whether two contexts hold the same values.
      def same_values?(one, other)
        one.size == other.size && one.all? { |key, value| other.key?(key) && Values.held?(value, other[key]) }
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

      # The fields one of the two maps names for a change at own, each with its steps: what reads that field,
      # what reads around it and what reads inside it. read is general, the path as reads_of writes it.
      def named(known, index, own, general, read)
        found = {}
        take = lambda do |key, itself|
          key_steps = known.steps[key]
          index[key].each do |dependent|
            placed = Views.place_dependent(known.steps[dependent], key_steps, own)
            # The fields at or inside this one are covered by validating it.
            next if !itself && Paths.starts_with?(placed, own)

            text = Paths.format_steps(placed)
            found[text] = placed unless text == itself
          end
        end
        take.call(read, Paths.format_steps(own)) if index.key?(read)
        # A change inside what a rule reads changes what it reads, so what reads around this field is a dependent
        # too, the nearest first and never the whole value. Only the prefixes are looked up, not the whole index.
        (own.length - 1).downto(1) do |length|
          key = Views.canonical_read(general[0, length])
          take.call(key, nil) if index.key?(key)
        end
        # A change here changes everything inside it, so what reads a field inside is a dependent too.
        canonical = general.map { |step| step.kind == :index ? Paths::ITEMS : step }
        index.each_key do |key|
          take.call(key, nil) if Views.inside?(key, read) && Paths.starts_with?(known.steps[key], canonical)
        end
        found
      end

      # Adds to list what a check in code or an option source reads, which makes its field one to validate again,
      # named as the check names it. One that reads its own field across rows or keys, such as a unique email,
      # makes the fields of the others dependents. A check can name any one row or key, which a schema's rules
      # cannot, so its paths are compared by step.
      def add_checked(list, known, found, own, general, read)
        checks = check_paths
        return if checks.empty?

        changed = found.values
        reached = known ? named(known, known.reaching, own, general, read).values : []
        # A check also waits while a field it reads, or its own, is malformed, so what changes the rules there
        # changes its answer.
        waits_for = lambda do |steps|
          changed.any? { |field| field.length >= steps.length && meets?(steps, field) } ||
            reached.any? { |field| meets?(steps, field) }
        end
        # Asked for every row or key at once, the field of the others is the field itself.
        others = own.any? { |step| step.kind == :items || step.kind == :values } ? read : nil
        seen = list.to_h { |target| [target, true] }
        heads = heads_of([own, *changed, *reached])
        checks.each do |check|
          # Paths that start with other keys never meet, so most checks of a large form are passed over at once.
          next if heads && check.heads && check.heads.none? { |head| heads.key?(head) }

          target = check.target
          next if seen.key?(target) || !(target == others || !Paths.starts_with?(check.steps, own))
          next unless check.reads.any? { |at| meets?(at, own) || waits_for.call(at) } ||
                      (check.steps.length < own.length && meets?(check.steps, own)) ||
                      waits_for.call(check.steps)

          seen[target] = true
          list << target
        end
      end

      # The keys paths start with, as a set, or nil where one is empty or starts with anything else.
      def heads_of(paths)
        heads = {}
        paths.each do |steps|
          head = steps.first
          return nil unless head && head.kind == :key

          heads[head.key] = true
        end
        heads
      end

      # Whether steps lead to, around or inside what others do, where [] is every index and * every key.
      # A loop, since each call compares every check.
      def meets?(steps, others)
        length = steps.length < others.length ? steps.length : others.length
        at = 0
        while at < length
          return false unless covers?(steps[at], others[at]) || covers?(others[at], steps[at])

          at += 1
        end
        true
      end

      # The paths of the checks of the schema's handle, for its reads and dependents, parsed once. An option
      # source that only searches reads fields too.
      def check_paths
        return [] unless @steps.empty?

        @check_paths ||= [*@options[:option_sources], *@options[:refine]].map do |owner|
          steps = Paths.parse(owner.path)
          reads = (owner.reads || []).map { |read| Paths.parse(read) }
          CheckPaths.new(steps, reads, Paths.format_steps(steps), heads_of([steps, *reads])&.keys)
        end.freeze
      end

      # The checks in code this handle runs, its sources' lookups first, then its refinements, its own or a field's share.
      def checks
        @checks ||= make_checks.freeze
      end

      def make_checks
        return [] if (@options[:option_sources] || []).empty? && (@options[:refine] || []).empty?

        result = []
        add = lambda do |key, message, kind, path, reads, callable|
          owner_steps = Paths.parse(path)
          parsed_reads = (reads || []).map { |read| Paths.parse(read) }
          next result << Check.new(key, message, kind, owner_steps, parsed_reads, callable, path.to_s) if @steps.empty?
          # A field's handle carries the checks at or inside it. One that reads other fields needs the whole
          # input, which only a view from the schema's root holds, unless it reads only inside the field, where
          # the issues it is matched against are.
          whole = root_view?
          next if owner_steps.length < @steps.length
          next if !whole && !parsed_reads.all? { |read| Paths.starts_with?(read, @steps) }
          next unless @steps.each_with_index.all? { |own, index| covers?(owner_steps[index], own) }

          inner = whole ? parsed_reads : parsed_reads.map { |read| read[@steps.length..] }
          result << Check.new(key, message, kind, owner_steps[@steps.length..], inner, callable, path.to_s)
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
        return found if value.equal?(ABSENT)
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

      # Whether the field a check reaches is one the value's rules have now, and does not leave out.
      def check_applies?(run, located, path)
        return true if path.empty?

        walk = Store::Walk.new(located.value, 0, Views.adjuster(run.match, store, false, run.matches), false)
        field = Store.locate(store, located.node, Paths.steps_of(path), located.lookup, walk)
        !field.nil? && !field.excluded
      end

      def report_check(run, located, code, check, path, given = nil)
        # The field as the value's mutations leave it, as the rules' issues name it, so one a mutation adds has its title.
        steps = Paths.steps_of(path)
        walk = Store::Walk.new(located.value, 0, Views.adjuster(run.match, store, false, run.matches), false)
        field = Store.locate(store, located.node, steps, located.lookup, walk)
        listed = list_title_of(located.node, steps, walk, located.lookup) ||
                 (path.all?(Integer) ? located.lookup.list_title : nil)
        lookup = if field
                   Engine.lookup(field.mpath, field.scopes, Engine.title_of(field.node, store) || listed, nil, nil,
                                 open_key_of(@steps + steps, field.mpath))
                 else
                   Engine.lookup(located.lookup.mpath + path.map(&:to_s), located.lookup.scopes)
                 end
        params = check.kind == :refine ? (given || {}).transform_keys(&:to_sym).merge(refine: check.key) : { optionSource: check.key }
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
          # A long lived handle can be asked for any row a request names, so what it keeps is bounded.
          @handles.clear if @handles.size >= MAX_FIELD_HANDLES && !@handles.key?(id)
          @handles[id] ||= Handle.new(@schemas, @key, @options, @steps + yield, @view, @form)
        end
      end

      # The node as the datafile holds it, whose every mutation and issue says what its rules read.
      def written
        root = store.resolve(@key)
        field = root && Store.locate(store, root.first, @steps)
        field&.node
      end

      # What a view's handles share, made again once the datafile or the context has changed.
      def shared_of(view)
        view.shared(store.entry(@key), store.context_version, store.edition)
      end

      # A view's values as its rules read them, read once for all its handles.
      def values_of(view, root, adjust, shared = shared_of(view))
        return view.values unless store.reads_input?(@key)

        shared.read ||= [read_view(root, view.values, Reading.new(adjust, store))]
        shared.read.first
      end

      # The node this handle describes, in a view with the matching mutations applied at every depth, and
      # whether the object it sits in requires it. With open, it keeps every variant, whichever one the
      # view's values say.
      def describe(view = nil, reads = false, open = false)
        root = store.resolve(@key)
        return nil unless root

        unless view
          described = lambda do |match, read|
            walk = plain_walk(match)
            field = Store.locate(store, root.first, @steps, nil, walk)
            next nil unless field
            next Described.new(field.node, field.required, field.excluded, nil, field.read_only) unless read || walk

            Described.new(Views.resolve_tree(field.node, ABSENT, walk ? walk.adjust : ->(node, _value) { node }, store, read, nil, true),
                          field.required, field.excluded, nil, field.read_only)
          end
          # What its keywords read follows the context around it, with no condition matched, and the mutations that
          # read the context alone are answered with it.
          return store.read(@key, nil) { |_context, match, read| described.call(match, reads ? read : nil) } if reads || store.context_mutates?(@key)

          return described.call(nil, nil)
        end
        # A view's mutations match in the schema's evaluation, with the view's context.
        # What the view shares is labelled before the read starts, so a context set during it is never taken for older.
        shared = shared_of(view)
        store.read(@key, view.context) do |_context, match, read|
          adjust = Views.adjust_once(Views.adjuster(match, store), shared.adjusted)
          field = Store.locate(store, root.first, @steps, nil, Store::Walk.new(values_of(view, root.first, adjust, shared), view.start, adjust, false))
          next nil unless field

          Described.new(Views.resolve_tree(field.node, field.value, adjust, store, reads ? read : nil, field.around, open || field.open),
                        field.required, field.excluded, field.value, field.read_only)
        end
      end

      # What a member derives from the node, kept until the datafile changes. A view's is kept until the
      # context or the sticky values change too, since its mutations' conditions read them, and so is that of
      # a schema whose keywords do. The block gets the node as the view describes it, which is worked out once
      # and only for what reads it, so what reads the schema as written never pays for it.
      def derive(kind, otherwise, describes = true)
        entry = store.entry(@key)
        return otherwise unless entry
        if Values.needs_stack?(nil, @steps, @view)
          return Values.on_full_stack { derive(kind, otherwise, describes) { |node, required, described| yield(node, required, described) } }
        end

        edition = store.edition
        reads = store.reads_values?(@key)
        context = @view || reads || store.context_mutates?(@key) ? store.context_version : nil
        # What is kept is read without the lock, as the SDK reads what it keeps: a hit costs a few lookups.
        memo = @memo
        unless memo && memo[:entry].equal?(entry) && memo[:edition] == edition && memo[:context] == context
          memo = @mutex.synchronize do
            unless @memo && @memo[:entry].equal?(entry) && @memo[:edition] == edition && @memo[:context] == context
              @memo = { entry: entry, edition: edition, context: context, made: {} }
            end
            @memo
          end
        end
        cached = memo[:made].fetch(kind, MISS)
        return cached unless cached.equal?(MISS)

        described = nil
        if describes
          described = memo.fetch(:described, MISS)
          if described.equal?(MISS)
            described = describe(@view, reads)
            @mutex.synchronize { memo[:described] = described unless memo.key?(:described) }
          end
        end
        made = yield(described&.node, described ? described.required : false, described)
        @mutex.synchronize { memo[:made][kind] = made }
        made
      end
    end
  end
end
