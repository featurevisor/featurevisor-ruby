# frozen_string_literal: true

require "json"

module Featurevisor
  # A package's conditions, such as a schema mutation's, as Core writes them,
  # answered by the instance's one engine in one dependency session whose feature
  # and variable leaves read as dependencies of the package's entry. The package's
  # readers answer the leaves only it knows, such as input. Conditions holding a
  # construct neither this SDK nor the readers know do not match, even under not.
  module PackageConditions
    # Bounds the checks kept for conditions a package makes up at run time, by text
    # and by object each. Past it, new conditions are checked on each call. Reports are kept apart, so no
    # construct is reported twice, and nothing is cleared until the datafile
    # changes, which also lets go of the conditions the checks keep.
    CHECKS_LIMIT = 4096
    EMPTY_READERS = {}.freeze
    private_constant :CHECKS_LIMIT, :EMPTY_READERS

    def self.match(instance, conditions, context, options, mod)
      options ||= {}
      type = (options[:type] || options["type"] || mod&.name || "package").to_s
      key = options[:key] || options["key"]
      readers = reader_map(options[:readers] || options["readers"])
      dependencies = instance.send(:get_evaluation_dependencies, context || {})
      session = dependencies[:__featurevisor_session] ||= EvaluationSession.new
      session.run({ type: type, __featurevisor_entry_key: key }) { answer(conditions, dependencies, readers, type, key) }
    rescue StandardError, SystemStackError => error
      instance.send(:report_diagnostic, {
        level: "error",
        code: "evaluation_error",
        message: "matchConditions failed",
        original_error: error,
        details: { type: type, key: key }.compact
      }, mod)
      false
    end

    # What a package evaluation's block reads with: the context after every
    # module's before_evaluation, as a getter's conditions see it, and conditions
    # answered with it in the evaluation's one dependency session.
    class Scope
      attr_reader :context

      def initialize(context, match)
        @context = context
        @match = match
      end

      # Answers conditions as the module API's match_conditions does, with readers
      # for leaves only the package knows, such as input. Calls with different
      # readers each read their own. Calls that read features or variables share the
      # evaluation's one dependency session, which is not safe across threads, so a
      # scope's matches that read them must not run concurrently.
      def match_conditions(conditions, readers = {})
        @match.call(conditions, readers)
      end
    end

    def self.evaluate(instance, request, mod)
      request ||= {}
      type = (request[:type] || request["type"]).to_s
      key = request[:key] || request["key"]
      details = { type: type, key: key }.compact
      dependencies = instance.send(:get_evaluation_dependencies, request[:context] || request["context"] || {})
      session = dependencies[:__featurevisor_session] ||= EvaluationSession.new
      # One session for every condition the package answers in this evaluation.
      session.run({ type: type, __featurevisor_entry_key: key }) do
        options = dependencies.merge(type: type, key: key)
        evaluated = before_modules(instance, options, mod, details)
        match = lambda do |conditions, readers|
          answer(conditions, evaluated, reader_map(readers), type, key)
        rescue StandardError, SystemStackError => error
          report(instance, error, details, mod, "matchConditions failed")
          false
        end
        yield Scope.new(evaluated[:context], match)
      end
    end

    # Every module's before_evaluation in registration order, as a getter runs them,
    # keeping the private options and the sticky sources they would otherwise lose.
    def self.before_modules(instance, options, mod, details)
      modules_manager = options[:modules_manager]
      return options unless modules_manager&.before_evaluation?

      private_options = options.select { |name, _| Evaluate.private_evaluation_option?(name) }
      public_options = options.reject { |name, _| Evaluate.private_evaluation_option?(name) }
      evaluated = modules_manager.run_before_evaluation_modules(public_options)
      evaluated = evaluated.reject { |name, _| Evaluate.private_evaluation_option?(name) }.merge(private_options)
      { sticky: :__featurevisor_sticky_features_source,
        sticky_variables: :__featurevisor_sticky_variables_source }.each do |field, source|
        next if evaluated[field].equal?(options[field])

        replacement = evaluated[field]
        evaluated[source] = -> { replacement }
      end
      evaluated
    rescue StandardError => error
      report(instance, error, details, mod, "beforeEvaluation failed")
      options
    end
    private_class_method :before_modules

    def self.report(instance, error, details, mod, message)
      instance.send(:report_diagnostic, {
        level: "error",
        code: "evaluation_error",
        message: message,
        original_error: error,
        details: details
      }, mod)
    end
    private_class_method :report

    # A package's readers by symbol, as conditions name them.
    def self.reader_map(readers)
      return EMPTY_READERS if readers.nil? || readers.empty?

      readers.transform_keys(&:to_sym)
    end
    private_class_method :reader_map

    # Whether a package's conditions match. Conditions written as JSON text, as Core
    # writes them by default, are parsed once per text for the datafile, and a bare
    # segment key stays a key. Conditions given as objects are matched as the package
    # holds them on each call, so a change it makes to them is read, those with text
    # keys converted to symbol keys each time. Each is checked once per text, or
    # object, and set of readers, a check costing one lookup after that.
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

          entry = check(checks, conditions, parsed, readers)
        end
        prepared = entry[0]
      elsif conditions.is_a?(Hash) || conditions.is_a?(Array)
        # Kept by identity, the key holding the conditions, so no other object takes their place.
        checks = datafile.package_object_checks
        entry = checks[conditions]
        if entry
          prepared = entry[4] ? symbolize(conditions) : conditions
        else
          text_keys = !symbol_keys?(conditions)
          prepared = text_keys ? symbolize(conditions) : conditions
          entry = check(checks, conditions, prepared, readers, text_keys)
        end
      else
        return UnifiedConditions.matches?(conditions, dependencies)
      end
      return false if unsupported?(entry, prepared, readers, datafile, dependencies, type, key)

      # A copy for this call's readers, never written into the dependencies a package
      # evaluation shares, so calls with different readers each read their own. A
      # segment failing closed anywhere in the block fails the whole block, even
      # under not.
      UnifiedConditions.matches?(prepared, readers.empty? ? dependencies : dependencies.merge(__featurevisor_readers: readers))
    end
    private_class_method :answer

    # A check of conditions with the first set of readers they are matched with: text
    # as parsed, or the object a package gave, which the entry holds so no other takes
    # its identity, those readers' names, the construct found or "" when the SDK knows
    # them all, later sets of readers, and whether the object has text keys to convert
    # on each call. Past the bound, a check is made for each call and not kept.
    def self.check(checks, identity, prepared, readers, text_keys = false)
      found = Supported.find_unsupported_condition(prepared, readers) || ""
      entry = [identity.is_a?(String) ? prepared : identity, reader_names(readers), found, nil, text_keys]
      checks[identity] = entry if checks.size < CHECKS_LIMIT
      entry
    end
    private_class_method :check

    # Whether a check's conditions hold a construct neither this SDK nor the readers
    # know, reported once for each entry, set of readers and construct. A later set
    # of readers checks the conditions as this call matches them.
    def self.unsupported?(entry, prepared, readers, datafile, dependencies, type, key)
      names = reader_names(readers)
      if entry[1] == names
        found = entry[2]
      else
        more = (entry[3] ||= {})
        found = more[names]
        found = more[names] = Supported.find_unsupported_condition(prepared, readers) || "" if found.nil?
      end
      return false if found.empty?

      if datafile.first_package_report?([type, key, names, found])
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

      # Frozen, since every later call shares it.
      parsed = JSON.parse(text, symbolize_names: true, freeze: true)
      # Text a package makes up at run time cannot grow the cache without bound. It
      # holds parses, not reports, so a clear costs nothing visible.
      cache.clear if cache.size >= 1000
      cache[conditions] = parsed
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

    # Whether every key of the conditions is a symbol, as the engine reads them.
    def self.symbol_keys?(value)
      case value
      when Hash then value.all? { |key, item| key.is_a?(Symbol) && symbol_keys?(item) }
      when Array then value.all? { |item| symbol_keys?(item) }
      else true
      end
    end
    private_class_method :symbol_keys?

    # Conditions with symbol keys, as the engine reads them, made on each call for
    # conditions a package gives with text keys. Plain values are taken as they are.
    def self.symbolize(value)
      case value
      when Hash
        result = {}
        value.each_pair { |key, item| result[key.to_sym] = Hash === item || Array === item ? symbolize(item) : item }
        result
      when Array then value.map { |item| Hash === item || Array === item ? symbolize(item) : item }
      else value
      end
    end
    private_class_method :symbolize
  end
end
