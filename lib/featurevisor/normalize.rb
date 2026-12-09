# frozen_string_literal: true

require "json"

module Featurevisor
  module Normalize
    class InvalidConditions < Hash
      def initialize
        super
        self[:or] = []
      end
    end

    class ParseFailure < StandardError; end

    def self.legacy(value, features = false)
      return value if value.is_a?(InvalidConditions)
      case value
      when String
        features ? { feature: value } : value
      when Array
        value.empty? ? "*" : value.map { |entry| legacy(entry, features) }
      when Hash
        group = %i[and or not].find { |name| value[name].is_a?(Array) }
        return value unless group
        return "*" if group == :and && value[group].empty?
        { group => value[group].map { |entry| legacy(entry, features) } }
      else
        value
      end
    end

    SELECTOR_KEYS = %i[segments requiredFeatures requiredVariables required].freeze
    JSON_START = /\A[\{\[\"]/
    private_constant :SELECTOR_KEYS, :JSON_START

    # Normalize one definition. Diagnostics are returned so callers can cache before
    # reporting. Conditions holding a construct this SDK does not know become
    # InvalidConditions, so they never match, with one condition_unsupported
    # diagnostic for the definition.
    def self.entity(kind, key, source, legacy = false, featurevisor_version = nil)
      definition = Definition.new(kind, key, legacy)
      # The kind's name, read from a symbol without making text.
      name = kind.is_a?(Symbol) ? kind.name : kind.to_s
      if name == "segment"
        value = definition.parse(source[:conditions])
        result = source.merge(conditions: legacy ? self.legacy(value) : value)
      else
        result = definition.select(source)
        if name == "feature"
          result[:traffic] = (source[:traffic] || []).map { |entry| definition.with_overrides(definition.select(entry)) }
          result[:force] = source[:force].map { |entry| definition.select(entry, legacy) } if source[:force]
          result[:variations] = source[:variations].map { |entry| definition.with_overrides(entry) } if source[:variations]
        else
          %i[overrides overrideProgram].each do |name|
            result[name] = source[name].map { |entry| definition.select(entry, legacy && name == :overrides) } if source[name]
          end
        end
      end
      errors = definition.errors
      errors << Supported.unsupported_diagnostic(kind, key, definition.unsupported, featurevisor_version) if definition.unsupported
      [result, errors]
    end

    # One definition being normalized: its diagnostics and the first construct this
    # SDK does not know. Methods of an object, since closures would be made for each
    # definition read.
    class Definition
      attr_reader :errors, :unsupported

      def initialize(kind, key, legacy)
        @kind = kind
        @key = key
        @legacy = legacy
        @errors = []
        @unsupported = nil
      end

      # Conditions as JSON text parsed, and checked for constructs this SDK does not know.
      def parse(value)
        parsed = value
        if value.is_a?(String) && json_text?(value)
          begin
            parsed = JSON.parse(value, symbolize_names: true)
          rescue JSON::ParserError => error
            @errors << { level: "error", code: "conditions_parse_error", message: "Error parsing conditions",
                         original_error: error,
                         details: { conditions: value, entityType: @kind.to_s, entityKey: @key.to_s } }
            return InvalidConditions.new
          end
        end
        # Segment keys, "*" and other values that are not objects keep their answers.
        return parsed unless parsed.is_a?(Array) || parsed.is_a?(Hash)

        found = Supported.find_unsupported_condition(parsed)
        return parsed unless found

        @unsupported ||= found
        InvalidConditions.new
      end

      # A rule, force entry or override with its conditions, segments and required
      # features as one selector.
      def select(entry, old = false)
        result = entry.reject { |name, _| SELECTOR_KEYS.include?(name) }
        parts = []
        if entry.key?(:conditions)
          value = parse(entry[:conditions])
          parts << (old ? Normalize.legacy(value) : value)
        end
        parts << Normalize.legacy(parse(entry[:segments])) if entry.key?(:segments)
        if entry.key?(:requiredFeatures)
          features = entry[:requiredFeatures]
          features = [features] unless features.is_a?(Array)
          parts << features.map { |value| Normalize.legacy(value, true) } unless features.empty?
        end
        if parts.any? { |part| part.is_a?(InvalidConditions) }
          result[:conditions] = InvalidConditions.new
        elsif parts.length == 1
          result[:conditions] = parts.first
        elsif !parts.empty?
          result[:conditions] = parts.flat_map { |part| part.is_a?(Array) ? (part.empty? ? [{ and: [] }] : part) : [part] }
        end
        result
      end

      def with_overrides(entry)
        return entry unless entry[:variableOverrides]

        entry.merge(variableOverrides: entry[:variableOverrides].transform_values do |values|
          values.map { |override| select(override, @legacy) }
        end)
      end

      private

      # Whether conditions text is JSON, starting with {, [ or " after any leading
      # whitespace, rather than a segment key. Text whose first byte is a printable
      # ASCII character, as segment keys and the JSON Core writes are, has nothing for
      # lstrip to remove, so its first byte answers without the copy lstrip makes.
      # Other text is read as before, broken encodings raising as they did.
      def json_text?(value)
        first = value.getbyte(0)
        if first && first > 32 && first < 127 && value.encoding.ascii_compatible? && value.valid_encoding?
          return first == 123 || first == 91 || first == 34
        end

        value.lstrip.match?(JSON_START)
      end
    end
    private_constant :Definition

    def self.datafile(source)
      errors = []
      result = source.dup
      { features: :feature, segments: :segment, variables: :variable }.each do |name, kind|
        next unless source[name]
        result[name] = source[name].each_with_object({}) do |(key, entry), values|
          values[key], diagnostics = entity(kind, key, entry, true, source[:featurevisorVersion])
          errors.concat(diagnostics)
        end
      end
      [result, errors]
    end
  end
end
