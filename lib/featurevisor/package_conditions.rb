# frozen_string_literal: true

require "json"

module Featurevisor
  # A package's conditions, such as a schema mutation's, as Core writes them,
  # answered by the instance's one engine in one dependency session whose feature
  # and variable leaves read as dependencies of the package's entry. The package's
  # readers answer the leaves only it knows, such as input. Conditions holding a
  # construct neither this SDK nor the readers know do not match, even under not.
  module PackageConditions
    # Bounds on what a package's conditions keep for the datafile, for conditions a
    # package makes up at run time: checks by text and by object each, parses of
    # text, and the reports made. A memory that reaches its bound starts over, so it
    # never holds more, a construct not seen before always reports, and one seen
    # before reports again at most once each time its memory starts over. A new
    # datafile starts them all over, and lets go of the conditions the checks keep.
    CHECKS_LIMIT = 4096
    PARSES_LIMIT = 1000
    REPORTS_LIMIT = 1000
    EMPTY_READERS = {}.freeze
    SYMBOL_KEY = 1
    TEXT_KEY = 2
    OTHER_KEY = 4
    TEXT_KEYS = :text
    MIXED_KEYS = :mixed
    PENDING_KEYS = :pending
    private_constant :CHECKS_LIMIT, :PARSES_LIMIT, :REPORTS_LIMIT, :EMPTY_READERS, :SYMBOL_KEY, :TEXT_KEY, :OTHER_KEY, :TEXT_KEYS, :MIXED_KEYS, :PENDING_KEYS

    def self.match(instance, conditions, context, options, mod)
      options ||= {}
      type = (options[:type] || options["type"] || mod&.name || "package").to_s
      key = options[:key] || options["key"]
      readers = reader_map(options[:readers] || options["readers"])
      dependencies = instance.send(:get_evaluation_dependencies, context || {})
      session = dependencies[:__featurevisor_session] ||= EvaluationSession.new
      session.run({ type: type, __featurevisor_entry_key: key }) { answer(conditions, dependencies, readers, type, key) }
    rescue *Modules::CAUGHT => error
      report(instance, error, type, key, "matchConditions failed")
      false
    end

    # What a package evaluation's block reads with: the context after every
    # module's before_evaluation, as a getter's conditions see it, and conditions
    # answered with it in the evaluation's one dependency session.
    class Scope
      # An evaluation with no module that changes its options makes them, and its dependency session, the first
      # time a condition, a read or the context asks, given the request's own context.
      def initialize(instance, dependencies, type, key, strict, failure = nil, requested = nil)
        @instance = instance
        @dependencies = dependencies
        @requested = requested
        @type = type
        @key = key
        @strict = strict
        @failure = failure
        @session = nil
      end

      # The evaluation's options and its one dependency session, made when first needed.
      def dependencies
        @dependencies ||= begin
          made = @instance.send(:get_evaluation_dependencies, @requested || {})
          session = made[:__featurevisor_session] ||= EvaluationSession.new
          made[:type] = @type
          made[:key] = @key
          session.begin_root({ type: @type, __featurevisor_entry_key: @key })
          @session = session
          made
        end
      end

      # Ends the session this scope made, once the evaluation is over.
      def finish
        @session&.finish
        @session = nil
      end

      def failure
        @failure
      end

      def context
        dependencies[:context]
      end

      # Answers conditions as the module API's match_conditions does, with readers
      # for leaves only the package knows, such as input. Calls with different
      # readers each read their own. Calls that read features or variables share the
      # evaluation's one dependency session, which is not safe across threads, so a
      # scope's matches that read them must not run concurrently.
      #
      # In evaluate, a condition that cannot be answered, such as one reading a
      # dependency cycle, fails the whole evaluation: it raises, and so does every
      # later call, so a package that rescues cannot answer in part. In read, it
      # does not match and reports evaluation_error.
      def match_conditions(conditions, readers = {})
        raise @failure if @failure

        PackageConditions.send(:answer, conditions, dependencies, PackageConditions.send(:reader_map, readers), @type, @key)
      rescue *Modules::CAUGHT => error
        if @strict
          @failure ||= error
          raise
        end
        PackageConditions.send(:report, @instance, error, @type, @key, "matchConditions failed")
        false
      end

      # What a condition's valueFrom reads, in the evaluation's one dependency session
      # with the entry as what asked for it: an attribute of the scope's context, or a
      # global variable or a feature's variable with its path, given as
      # { attribute: }, { variable:, path: } or { feature:, variable:, path: }. A source
      # with no value gives Featurevisor::Conditions.missing_value, which differs from
      # null. A read that fails, such as a variable that reads itself, fails the
      # evaluation in evaluate, and in read only itself.
      def read(source)
        raise @failure if @failure
        return Conditions.missing_value unless source.is_a?(Hash)

        UnifiedConditions.send(:read, UnifiedConditions.send(:symbol_keys, source), dependencies)
      rescue *Modules::CAUGHT => error
        if @strict
          @failure ||= error
          raise
        end
        PackageConditions.send(:report, @instance, error, @type, @key, "read failed")
        Conditions.missing_value
      end
    end

    # A package's evaluation of one of its entries, for the module API's read and,
    # strict, its evaluate. The request's context is merged over the instance's and
    # every module's before_evaluation runs in the evaluation's one dependency session,
    # then the block runs with the scope. read returns what the block returns.
    # evaluate keeps the first failure, a module's or a condition's, fails every
    # condition after it, and answers through after_evaluation and observe_evaluation,
    # with "error" after any failure.
    def self.evaluate(instance, request, _mod, strict, &callback)
      request ||= {}
      type = (request[:type] || request["type"]).to_s
      key = request[:key] || request["key"]
      manager = instance.send(:package_modules_manager)
      # No module changes the options before the evaluation, so nothing is made that nothing asks for.
      unless manager.membership.before_evaluation
        return evaluate_lazily(instance, request, manager, type, key, &callback) if strict

        scope = Scope.new(instance, nil, type, key, false, nil, request[:context] || request["context"])
        begin
          return callback.call(scope)
        ensure
          scope.finish
        end
      end
      # The evaluation's own options, naming the entry, made once and never shared.
      dependencies = instance.send(:get_evaluation_dependencies, request[:context] || request["context"] || {})
      session = dependencies[:__featurevisor_session] ||= EvaluationSession.new
      dependencies[:type] = type
      dependencies[:key] = key
      unless strict
        # One session for every condition the package answers in this evaluation.
        return session.run({ type: type, __featurevisor_entry_key: key }) do
          evaluated = begin
            before_modules(dependencies)
          rescue *Modules::CAUGHT => error
            # A read goes on with the options from before the phase.
            report(instance, error, type, key, "beforeEvaluation failed")
            dependencies
          end
          callback.call(Scope.new(instance, evaluated, type, key, false))
        end
      end

      evaluation = nil
      context = nil
      session.run({ type: type, __featurevisor_entry_key: key }) do
        failure = nil
        evaluated = begin
          before_modules(dependencies)
        rescue *Modules::CAUGHT => error
          # None of the phase's changes apply, and the evaluation fails.
          failure = error
          dependencies
        end
        context = evaluated[:context]
        scope = Scope.new(instance, evaluated, type, key, true, failure)
        evaluation = begin
          answered = failure ? nil : callback.call(scope)
          # A failure, a module's or a condition's, fails the answer whatever the block did with it.
          failure = scope.instance_variable_get(:@failure)
          raise failure if failure

          evaluation_of(answered, evaluated, dependencies[:modules_manager], type, key)
        rescue *Modules::CAUGHT => error
          failure = scope.instance_variable_get(:@failure) || error
          report(instance, failure, type, key, "Package evaluation failed")
          { type: type, key: key, reason: Featurevisor::EvaluationReason::ERROR, error: failure }
        end
      end
      # Observed once the evaluation's session has ended, as a getter's is.
      modules_manager = dependencies[:modules_manager]
      modules_manager.observe(evaluation, context, "application") unless modules_manager.membership.observers.empty?
      evaluation
    end

    # evaluate for an instance whose modules leave the options as they are before an evaluation: the options
    # and the dependency session are made the first time a condition, a read or a module after the evaluation
    # asks for them, so an evaluation that asks for none makes none.
    def self.evaluate_lazily(instance, request, manager, type, key, &callback)
      scope = Scope.new(instance, nil, type, key, true, nil, request[:context] || request["context"])
      begin
        answered = callback.call(scope)
        # A failure, a condition's, fails the answer whatever the block did with it.
        failure = scope.failure
        raise failure if failure

        evaluation = evaluation_of(answered, scope, manager, type, key)
      rescue *Modules::CAUGHT => error
        failure = scope.failure || error
        report(instance, failure, type, key, "Package evaluation failed")
        evaluation = { type: type, key: key, reason: Featurevisor::EvaluationReason::ERROR, error: failure }
      end
      # Observed as a getter's is, once the evaluation's session has ended.
      observers = manager.membership.observers
      context = observers.empty? ? nil : scope.context
      scope.finish
      manager.observe(evaluation, context, "application") unless observers.empty?
      evaluation
    ensure
      scope&.finish
    end
    private_class_method :evaluate_lazily

    # The evaluation a block's answer makes, a new hash { type:, key:, reason:, details: },
    # through every module's after_evaluation, which the instance's own modules run.
    def self.evaluation_of(answered, options, modules_manager, type, key)
      reason = answered[:reason] if answered.is_a?(Hash)
      unless reason.is_a?(String)
        # An answer with text keys, or a reason as a symbol, read once the usual shape is not there.
        reason = answered["reason"] if reason.nil? && answered.is_a?(Hash)
        reason = reason.name if reason.is_a?(Symbol)
        unless reason.is_a?(String)
          raise TypeError, "The callback of evaluate for #{type} #{key.to_s.inspect} answered no reason. " \
                           "Answer { reason:, details: }, or use read for a result that is not an answer."
        end
      end
      # An error is raised, so it has an error, one diagnostic and no after_evaluation.
      if reason == Featurevisor::EvaluationReason::ERROR
        raise "The callback of evaluate for #{type} #{key.to_s.inspect} answered error. Raise the error instead."
      end

      details = answered[:details]
      details = answered["details"] if details.nil? && !answered.key?(:details)
      evaluation = details.nil? ? { type: type, key: key, reason: reason } : { type: type, key: key, reason: reason, details: details }
      membership = modules_manager.membership
      return evaluation unless membership.after_evaluation

      options = options.dependencies if options.is_a?(Scope)
      modules_manager.run_after_evaluation_modules(evaluation, Evaluate.public_options(options), membership)
    end
    private_class_method :evaluation_of

    # Every module's before_evaluation in registration order, as a getter runs them,
    # keeping the private options, the instance's state and the sticky sources they would
    # otherwise lose, whatever options a module built. Modules get a copy without the
    # SDK's own options, and the options are used only once every module has returned,
    # so a phase in which one raises leaves no change.
    def self.before_modules(options)
      modules_manager = options[:modules_manager]
      membership = modules_manager.membership
      return options unless membership.before_evaluation

      evaluated = modules_manager.run_before_evaluation_modules(Evaluate.public_options(options), membership)
      evaluated = Evaluate.with_own_state(evaluated, options)
      { sticky: :__featurevisor_sticky_features_source,
        sticky_variables: :__featurevisor_sticky_variables_source }.each do |field, source|
        next if evaluated[field].equal?(options[field])

        replacement = evaluated[field]
        evaluated[source] = -> { replacement }
      end
      evaluated
    end
    private_class_method :before_modules

    # One evaluation_error, which reaches every diagnostic subscriber, the calling module's own included.
    def self.report(instance, error, type, key, message)
      instance.send(:report_diagnostic, {
        level: "error",
        code: "evaluation_error",
        message: message,
        original_error: error,
        details: key.nil? ? { type: type } : { type: type, key: key }
      })
    end
    private_class_method :report

    # A package's readers by symbol, as conditions name them.
    def self.reader_map(readers)
      return EMPTY_READERS if readers.nil? || readers.empty?
      # Symbol keys, as a package usually gives them, need no copy.
      return readers if readers.all? { |name, _| name.is_a?(Symbol) }

      readers.transform_keys(&:to_sym)
    end
    private_class_method :reader_map

    # Whether a package's conditions match. Conditions written as JSON text, as Core
    # writes them by default, are parsed once per text for the datafile, and a bare
    # segment key stays a key. Conditions given as objects are matched as the package
    # holds them on each call, so a change it makes to them is read: with symbol keys
    # or text keys as they are, and with both as a copy with symbol keys made each
    # time. Each is checked once per text, or object, and set of readers, a check
    # costing one lookup after that.
    def self.answer(conditions, dependencies, readers, type, key)
      datafile = dependencies[:datafile]
      if conditions.is_a?(String)
        checks = datafile.package_checks
        entry = checks[conditions]
        if entry.nil?
          text = conditions.lstrip
          return UnifiedConditions.matches?(conditions, dependencies) unless text.start_with?("{", "[", "\"")

          parsed = parsed_text(conditions, text, dependencies)
          return false if parsed.nil?
          # Text holding a segment key, as JSON.
          return UnifiedConditions.matches?(parsed, dependencies) unless parsed.is_a?(Hash) || parsed.is_a?(Array)

          entry = check(datafile, checks, conditions, parsed, readers)
        end
      elsif conditions.is_a?(Hash) || conditions.is_a?(Array)
        # Kept by identity, the key holding the conditions, so no other object takes their place.
        checks = datafile.package_object_checks
        entry = checks[conditions]
        # The copy a check of text keys makes is matched on its own call, the values
        # being those the conditions hold now. Later calls read the conditions.
        entry, copy = check_object(datafile, checks, conditions, readers) if entry.nil?
      else
        return UnifiedConditions.matches?(conditions, dependencies)
      end
      return false if unsupported?(entry, readers, datafile, dependencies, type, key)

      # A copy for this call's readers, never written into the dependencies a package
      # evaluation shares, so calls with different readers each read their own. A
      # segment failing closed anywhere in the block fails the whole block, even
      # under not.
      options = readers.empty? ? dependencies : dependencies.merge(__featurevisor_readers: readers)
      keys = entry[4]
      return UnifiedConditions.matches?(entry[0], options) if keys.nil?
      return UnifiedConditions.matches?(copy, options) if copy

      # Walked for their keys once, when they are matched a second time.
      keys = entry[4] = keys_of(entry[0]) if keys == PENDING_KEYS
      return UnifiedConditions.text_matches?(entry[0], options) if keys == TEXT_KEYS

      UnifiedConditions.matches?(symbol_keys(entry[0]), options)
    end
    private_class_method :answer

    # A check of conditions with the first set of readers they are matched with: text
    # as parsed, or the object a package gave, which the entry holds so no other takes
    # its identity, those readers' names, the construct found or "" when the SDK knows
    # them all, later sets of readers, and how the object names its keys. Past the
    # bound, a check is made for each call and not kept.
    def self.check(datafile, checks, text, parsed, readers)
      keep(datafile, checks, text, parsed, readers, Supported.find_unsupported_condition(parsed, readers), nil)
    end
    private_class_method :check

    # An object is checked as the package gives it first. With symbol keys, as the
    # engine reads them, that is the whole check, since a check that finds nothing
    # has seen only keys it knows, so objects made for each call pay for nothing
    # else. Only when it finds something is the object checked again as a copy with
    # symbol keys, which this call matches. Which keys it holds, text alone or both
    # kinds, is worked out only if it is matched again, so conditions made for each
    # call never pay for it. Returns the check and the copy.
    def self.check_object(datafile, checks, conditions, readers)
      return [keep(datafile, checks, conditions, conditions, readers, nil, nil), nil] \
        unless Supported.find_unsupported_condition(conditions, readers)

      copy = symbol_keys(conditions)
      found = Supported.find_unsupported_condition(copy, readers)
      [keep(datafile, checks, conditions, conditions, readers, found, PENDING_KEYS), copy]
    end
    private_class_method :check_object

    def self.keep(datafile, checks, identity, prepared, readers, found, keys)
      entry = [prepared, reader_names(readers), found || "", nil, keys]
      datafile.keep_package(checks, identity, entry, CHECKS_LIMIT)
    end
    private_class_method :keep

    # Whether a check's conditions hold a construct neither this SDK nor the readers
    # know, reported once for each entry, set of readers and construct. A later set
    # of readers checks the conditions as this call matches them.
    def self.unsupported?(entry, readers, datafile, dependencies, type, key)
      names = reader_names(readers)
      if entry[1] == names
        found = entry[2]
      else
        more = (entry[3] ||= {})
        found = more[names]
        if found.nil?
          checked = entry[4].nil? ? entry[0] : symbol_keys(entry[0])
          found = more[names] = Supported.find_unsupported_condition(checked, readers) || ""
        end
      end
      return false if found.empty?

      if datafile.first_package_report?([type, key, names, found], REPORTS_LIMIT)
        dependencies[:__featurevisor_instance].send(
          :report_diagnostic, Supported.unsupported_diagnostic(type, key, found, datafile.featurevisor_version)
        )
      end
      true
    end
    private_class_method :unsupported?

    # The names of a package's readers apart from their order, as a check is kept by them.
    def self.reader_names(readers)
      return "" if readers.empty?
      return readers.each_key { |name| break name.name } if readers.size == 1

      readers.keys.map(&:name).sort.join("\0")
    end
    private_class_method :reader_names

    # JSON text parsed once per text for the current datafile. Text that does not
    # parse is reported on every call, as JavaScript does, and never kept.
    def self.parsed_text(conditions, text, dependencies)
      cache = dependencies[:datafile].package_conditions
      # One lookup, so a clear from another thread between two cannot lose the parse.
      parsed = cache[conditions]
      return parsed if parsed

      # Frozen, since every later call shares it. Text a package makes up at run time
      # cannot grow the cache without bound. It holds parses, not reports, so starting
      # over costs nothing visible.
      parsed = JSON.parse(text, symbolize_names: true, freeze: true)
      dependencies[:datafile].keep_package(cache, conditions, parsed, PARSES_LIMIT)
    rescue JSON::ParserError => error
      dependencies[:__featurevisor_instance]&.send(:report_diagnostic, {
        level: "error",
        code: "conditions_parse_error",
        message: "Error parsing conditions",
        original_error: error,
        details: { conditions: conditions }
      })
      nil
    end
    private_class_method :parsed_text

    # How conditions the check found something in, as the package gives them, name
    # their keys, kept by identity with their check, since a package that changes its
    # shape passes a new object: TEXT_KEYS when every key is text, as JSON.parse
    # leaves them, and MIXED_KEYS otherwise, matched as a copy.
    def self.keys_of(conditions)
      key_kinds(conditions) == TEXT_KEY ? TEXT_KEYS : MIXED_KEYS
    end
    private_class_method :keys_of

    # The kinds of keys conditions hold, as bits. A hash that answers for keys it does
    # not hold, or compares keys by identity, would read differently from its copy,
    # so one with text keys is matched as a copy, as one with both kinds is.
    def self.key_kinds(value)
      kinds = 0
      if value.is_a?(Hash)
        kinds |= OTHER_KEY if value.compare_by_identity? || value.default_proc || !value.default.nil?
        value.each_pair do |key, item|
          kinds |= if key.is_a?(Symbol) then SYMBOL_KEY
                   elsif key.is_a?(String) then TEXT_KEY
                   else OTHER_KEY
                   end
          kinds |= key_kinds(item) if item.is_a?(Hash) || item.is_a?(Array)
        end
      elsif value.is_a?(Array)
        value.each { |item| kinds |= key_kinds(item) if item.is_a?(Hash) || item.is_a?(Array) }
      end
      kinds
    end
    private_class_method :key_kinds

    # A copy with symbol keys, as the engine reads them, made on each call for
    # conditions a package gives with keys of both kinds, and for checking.
    def self.symbol_keys(conditions)
      UnifiedConditions.send(:symbol_keys, conditions)
    end
    private_class_method :symbol_keys
  end
end
