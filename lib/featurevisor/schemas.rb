# frozen_string_literal: true

require "featurevisor"

module Featurevisor
  # Validates data against the schemas a Featurevisor datafile carries, with the
  # same rules, messages and conditions as @featurevisor/schemas in JavaScript.
  #
  #   schemas = Featurevisor::Schemas.create(f)
  #   result = schemas.validate("signUp", params)
  #   render json: result.flatten, status: :unprocessable_entity unless result.valid?
  module Schemas
    # One problem with a value, with what an application needs to word it.
    Issue = Struct.new(:message, :path, :code, :params, :schema, :mutation) do
      # The path as a field name with dots, such as "items.0.name".
      def field
        Paths.format_path(path)
      end

      def with(message: self.message, mutation: self.mutation)
        Issue.new(message, path, code, params, schema, mutation)
      end

      def to_s
        "#{path.empty? ? "" : "#{field}: "}#{message} (#{code})"
      end
    end

    # Issues' messages grouped by field, in the shape of Zod's flattenError.
    Flattened = Struct.new(:form_errors, :field_errors)

    FLATTEN = lambda do |issues|
      form = []
      fields = Hash.new { |hash, key| hash[key] = [] }
      issues.each { |issue| issue.path.empty? ? form << issue.message : fields[issue.field] << issue.message }
      Flattened.new(form, Hash[fields])
    end
    private_constant :FLATTEN

    # What validating a value found: its issues, empty when it passes, and its value. A value the rules read as
    # it is, is the one given. A value they changed is the value as they read it, and one with issues is the one given.
    Result = Struct.new(:value, :issues) do
      def valid?
        issues.empty?
      end

      # The issues by field, for showing them next to inputs or in an error response.
      def flatten
        FLATTEN.call(issues)
      end
    end

    # Raised by parse when a value fails, with the issues found.
    class ValidationError < StandardError
      attr_reader :schema, :issues

      def initialize(schema, issues)
        @schema = schema
        @issues = issues
        count = issues.length == 1 ? "1 issue" : "#{issues.length} issues"
        super("#{schema}: #{count}. #{issues.first&.message}".strip)
      end

      def flatten
        FLATTEN.call(issues)
      end
    end

    # What a message function and a translator get besides the issue: the context validation uses.
    class MessageInfo
      def initialize(make)
        @make = make
        @mutex = Mutex.new
      end

      # The instance's context, with any given to the validation merged over it, merged only when read.
      def context
        @mutex.synchronize { @context ||= @make.call }
      end
    end

    # What a check in code gets besides the value at its path: the whole input and the context.
    CheckInfo = Struct.new(:input, :context) do
      # The value at a path in the input, such as "password" or "items.0.name", or nil.
      def read(path)
        Paths.parse(path).reduce(input) do |current, step|
          case step.kind
          when :key then current.is_a?(Hash) ? current[step.key] : (return nil)
          when :index then current.is_a?(Array) ? current[step.index] : (return nil)
          else return nil
          end
        end
      end
    end

    # A check in code that rules cannot express, such as whether a username is
    # taken. check gets the value at its path and the CheckInfo, and passes with
    # true. It runs after the rules, and only where they found no issue at or
    # inside its path, nor in a field it reads. A check that raises reports refineError.
    #
    #   Refinement.new(key: "passwordsMatch", path: "confirm", reads: ["password"],
    #                  message: "Passwords must match",
    #                  check: ->(value, info) { value == info.read("password") })
    Refinement = Struct.new(:key, :check, :path, :reads, :message, keyword_init: true) do
      def initialize(key:, check:, path: "", reads: [], message: nil)
        super
      end
    end

    # Choices for a field that come from the application, such as cities from a
    # service: search suggests them as a person types, and lookup checks a value
    # when validating, nil or false for none and a hash for what it says about the
    # choice, which reports enum when it finds nothing.
    OptionSource = Struct.new(:key, :path, :search, :lookup, :reads, :message, keyword_init: true) do
      def initialize(key:, path:, search: nil, lookup: nil, reads: [], message: nil)
        super
      end
    end

    # The HTML validation attributes a field's rules imply, nil where the rules set none.
    Constraints = Struct.new(:required, :min_length, :max_length, :min, :max, :step, :multiple, keyword_init: true) do
      def initialize(required: false, min_length: nil, max_length: nil, min: nil, max: nil, step: nil, multiple: false)
        super
      end

      # The constraints as HTML attributes, only those set.
      def attributes
        { required: required || nil, minlength: min_length, maxlength: max_length, min: min, max: max, step: step,
          multiple: multiple || nil }.compact
      end
    end

    # A choice a field allows, as its value with what the schema says about it, such as its title.
    SchemaOption = Struct.new(:value, :fields) do
      def self.build(value, entry)
        fields = (entry || {}).transform_keys(&:to_s)
        fields["value"] = value
        new(value, fields.freeze)
      end

      def title
        fields["title"].is_a?(String) ? fields["title"] : nil
      end

      def [](name)
        fields[name.to_s]
      end
    end

    # Validates against the schemas of a Featurevisor instance's datafile. It holds
    # no copy of them: every handle reads the current datafile when it is used, so
    # a new datafile takes effect at the next validation.
    class Instance
      def initialize(f, messages: nil, translate: nil)
        @store = Store.new(f)
        @messages = (messages || {}).transform_keys(&:to_s)
        @translate = translate
        @handles = {}
        @listeners = {}
        @mutex = Mutex.new
      end

      # A schema's handle, the same one for the same key, or one with a form's
      # messages by field path, refinements and option sources.
      def get(key, messages: nil, refine: nil, option_sources: nil)
        if messages || refine || option_sources
          return Handle.new(self, key, { messages: messages, refine: refine, option_sources: option_sources })
        end

        # Kept only for a key the datafile has, so asking for keys it lacks keeps nothing.
        @mutex.synchronize do
          next @handles[key] if @handles.key?(key)

          handle = Handle.new(self, key)
          @handles[key] = handle if @store.entry(key)
          handle
        end
      end

      def validate(key, value, context: nil)
        get(key).validate(value, context: context)
      end

      def valid?(key, value, context: nil)
        get(key).valid?(value, context: context)
      end

      # The value, or a ValidationError with the issues found.
      def parse(key, value, context: nil)
        get(key).parse(value, context: context)
      end

      # The keys of the schemas the datafile carries, sorted.
      def keys
        @store.keys
      end

      # Whether the datafile carries a schema.
      def key?(key)
        !@store.entry(key).nil?
      end

      # Stops every subscription and removes the module from the Featurevisor instance.
      def close
        stops = @mutex.synchronize { @listeners.values.tap { @listeners.clear } }
        stops.each(&:call)
        @store.close
      end

      private

      attr_reader :store, :messages, :translate

      def listen(&callback)
        stop = @store.f.on("datafile_set", ->(_details) { callback.call })
        id = Object.new
        @mutex.synchronize { @listeners[id] = stop }
        lambda do
          current = @mutex.synchronize { @listeners.delete(id) }
          current&.call
        end
      end
    end

    # Issues in the order a person reads the form, for an error summary or for focusing the first field with
    # an issue: issues about the whole value first, then by the handle's fields in their order, depth first,
    # rows by index, with a key the schema does not describe after those it does. Give it the handle with_input
    # makes for the value, when mutations or a choice bring some of the fields. Issues at one place keep the
    # order they came in. Validation itself promises no order, since each platform walks a value in its own.
    # The issues can be any that respond to path, such as findings of a server's own.
    def self.order_issues(issues, handle)
      names = {}.compare_by_identity
      names_of = ->(at) { names[at] ||= at.fields.map(&:name) }
      beyond = 2**53 - 1
      rank_of = lambda do |issue|
        at = handle
        issue.path.map do |step|
          if step.is_a?(Integer)
            at = at&.field(step.to_s)
            next step
          end
          position = at && names_of.call(at).index(step)
          # Past every field the schema describes, and nothing below it is ordered.
          at = position ? at.fields[position] : nil
          position || beyond
        end
      end
      ranked = issues.each_with_index.map { |issue, index| [issue, index, rank_of.call(issue)] }
      # Arrays compare by their first difference, a place before the places inside it, and then by the order they came in.
      ranked.sort_by { |_issue, index, rank| [rank, index] }.map(&:first)
    end

    # Schemas for the instance create_featurevisor returns. Pass a child's context to validate instead of a child.
    def self.create(f, messages: nil, translate: nil)
      Instance.new(f, messages: messages, translate: translate)
    end
  end
end

require_relative "schemas/values"
require_relative "schemas/support"
require_relative "schemas/formats"
require_relative "schemas/keywords"
require_relative "schemas/variants"
require_relative "schemas/engine"
require_relative "schemas/reading"
require_relative "schemas/views"
require_relative "schemas/store"
require_relative "schemas/derived"
require_relative "schemas/form_data"
require_relative "schemas/handle"

module Featurevisor
  module Schemas
    private_constant :Derived, :Engine, :FormData, :Formats, :Keywords, :Messages, :Paths, :Patterns, :Reading, :Store,
                     :Values, :Variants, :Views
  end
end
