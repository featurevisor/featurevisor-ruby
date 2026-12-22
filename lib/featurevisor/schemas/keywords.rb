# frozen_string_literal: true

module Featurevisor
  module Schemas
    # Limits and choices a schema reads when it validates, from an attribute, a variable or a table, rather
    # than holds. A source is a Hash such as { attribute: "limit" }, { variable:, path: } or { lookup:, key: }.
    module Keywords
      # The keywords whose value a schema can read when it validates, rather than hold.
      READ_KEYWORDS = %i[minimum maximum exclusiveMinimum exclusiveMaximum minLength maxLength minItems maxItems enum].freeze
      # Those that hold a number and cannot read one, or text, in this release.
      FIXED_KEYWORDS = %i[multipleOf pattern uniqueItems type].freeze
      SOURCE_KEYS = %i[attribute variable feature path lookup key ifMissing].freeze
      # What a source outside the schema is named by.
      SOURCE_FIELDS = %i[attribute variable feature path].freeze
      ABSENT = Values::ABSENT
      # Why a read gave no value a keyword can use, and what ifMissing: skip left out.
      Problem = Struct.new(:code, :keyword, :read)
      Resolved = Struct.new(:rules, :problem, :skipped)

      module_function

      NONE = [].freeze

      # The keywords of a node that read their value, since no keyword that can be one holds a map otherwise.
      # Most nodes read nothing, which allocates nothing.
      def read_keywords(node)
        found = nil
        READ_KEYWORDS.each { |keyword| (found ||= []) << keyword if node[keyword].is_a?(Hash) }
        found || NONE
      end

      # Whether an annotation's default is a read: a map that names one, on a field that is no object.
      def default_read?(node)
        annotations = node[:annotations]
        return false unless annotations.is_a?(Hash)

        value = annotations[:default]
        value.is_a?(Hash) && node[:type] != "object" && value.keys.all? { |key| SOURCE_KEYS.include?(key) } &&
          %i[attribute variable lookup].any? { |key| value.key?(key) }
      end

      # What a lookup's table or key holds that this release does not know, or nil: a source, or the one
      # thing only it can be, a table or an input. An empty text says the part is no map at all.
      def unsupported_part(part, own)
        return "" unless part.is_a?(Hash)

        unknown = part.keys.find { |key| key != own && !SOURCE_FIELDS.include?(key) }
        return ".#{unknown}" if unknown

        %i[attribute variable].push(own).any? { |key| part.key?(key) } ? nil : ""
      end

      # The part of a node's reads this release does not know, as a keyword's path, such as maximum.sum, or nil.
      # A source, or a way to treat a missing one, from a newer release fails closed, as a newer keyword does.
      def unsupported_read(node)
        FIXED_KEYWORDS.each { |keyword| return keyword.to_s if node[keyword].is_a?(Hash) }
        read_keywords(node).each do |keyword|
          source = node[keyword]
          unknown = source.keys.find { |key| !SOURCE_KEYS.include?(key) }
          return "#{keyword}.#{unknown}" if unknown

          if source.key?(:lookup)
            table = unsupported_part(source[:lookup], :table)
            return "#{keyword}.lookup#{table}" if table
            key = unsupported_part(source[:key], :input)
            return "#{keyword}.key#{key}" if key
          elsif !source.key?(:attribute) && !source.key?(:variable)
            return keyword.to_s
          end
          missing = source[:ifMissing]
          next unless source.key?(:ifMissing)
          return "#{keyword}.ifMissing" unless %w[fail skip].include?(missing) || (missing.is_a?(Hash) && missing.key?(:value))
        end
        nil
      end

      # Whether a source is a lookup keyed by a field of the object around, which has no value yet.
      def waits_for_key?(source, around)
        return false unless source[:lookup].is_a?(Hash) && source[:key].is_a?(Hash) && source[:key][:input].is_a?(String)

        key = Engine.read_input(around, source[:key][:input])
        key.equal?(ABSENT) || key.nil?
      end

      # What a source gives: an input of the object around the field, an entry of a table by a key of any
      # kind, or what the SDK reads. ABSENT without a value.
      def read_source(source, read, around)
        return Engine.read_input(around, source[:input]) if source[:input].is_a?(String)
        return read.call(source) unless source[:lookup].is_a?(Hash)

        lookup = source[:lookup]
        key = source[:key].is_a?(Hash) ? read_source(source[:key], read, around) : ABSENT
        return ABSENT unless key.is_a?(String) || Values.number?(key) || Values.boolean?(key)

        table = lookup[:table].is_a?(Hash) ? lookup[:table] : read.call(lookup)
        return ABSENT unless table.is_a?(Hash)

        name = key.is_a?(String) ? key : Values.stringify(key)
        # A table the datafile holds has symbol keys, and one a variable holds may have either.
        return table[name] if table.key?(name)

        symbol = name.to_sym
        table.key?(symbol) ? table[symbol] : ABSENT
      end

      # The fields of the object around a field that a source reads, through a lookup's key.
      def inputs_of_source(source, &found)
        return unless source.is_a?(Hash)

        found.call(source[:input]) if source[:input].is_a?(String)
        inputs_of_source(source[:key], &found)
      end

      # A source in words, for a diagnostic.
      def describe(source)
        if source[:lookup].is_a?(Hash)
          table = source[:lookup][:table].is_a?(Hash) ? "a table" : describe(source[:lookup])
          return "the entry of #{table} for #{source[:key].is_a?(Hash) ? describe(source[:key]) : "no key"}"
        end
        return "input #{JSON.generate(source[:input])}" unless source[:input].nil?
        return "attribute #{JSON.generate(source[:attribute])}" unless source[:attribute].nil?

        source[:feature].nil? ? "variable #{JSON.generate(source[:variable])}" : "variable #{JSON.generate(source[:variable])} of feature #{JSON.generate(source[:feature])}"
      end

      # Whether a value that was read can be a keyword's: a finite bound, a whole length or count, or a list.
      def fits?(keyword, value)
        return value.is_a?(Array) if keyword == :enum
        return false unless Values.finite_number?(value)

        keyword.to_s.end_with?("imum") || (Values.integer?(value) && value >= 0)
      end

      # A node's keywords with each read answered. It stops at the first read with no value the keyword can
      # use, unless the read says to skip the keyword or what to use instead. null counts as no value, since
      # no keyword takes it.
      def resolve(node, names, read, around)
        rules = node.dup
        resolved = Resolved.new(rules, nil, [])
        names.each do |keyword|
          source = node[keyword]
          # A form not filled in yet has no value for a field a lookup is keyed by, which is no fault of the schema's,
          # so the limit waits for it, as an entry waits, and says nothing. A value ifMissing gives is what the author
          # said to use without one.
          if !source[:ifMissing].is_a?(Hash) && waits_for_key?(source, around)
            rules.delete(keyword)
            next
          end
          value = read_source(source, read, around)
          if value.equal?(ABSENT) || value.nil?
            missing = source[:ifMissing]
            if missing == "skip"
              resolved.skipped << [keyword.to_s, describe(source)]
              rules.delete(keyword)
              next
            end
            unless missing.is_a?(Hash)
              resolved.problem = Problem.new("schema_read_missing", keyword.to_s, describe(source))
              return resolved
            end
            value = missing[:value]
          end
          unless fits?(keyword, value)
            resolved.problem = Problem.new("schema_read_invalid", keyword.to_s, describe(source))
            return resolved
          end
          rules[keyword] = value
        end
        resolved
      end

      # A node as a form reads it: each keyword with its value, and without the ones whose value is missing
      # or does not fit, which validating reports. An annotation's default that is read is answered too, or
      # left out.
      def describe_node(node, read, around)
        described = node
        read_keywords(node).each do |keyword|
          resolved = resolve(node, [keyword], read, around)
          described = node.dup if described.equal?(node)
          if resolved.problem || !resolved.rules.key?(keyword)
            described.delete(keyword)
          else
            described[keyword] = resolved.rules[keyword]
          end
        end
        if default_read?(node)
          annotations = node[:annotations].dup
          source = annotations[:default]
          value = read_source(source, read, around)
          value = source[:ifMissing][:value] if (value.equal?(ABSENT) || value.nil?) && source[:ifMissing].is_a?(Hash)
          if value.equal?(ABSENT) || value.nil? then annotations.delete(:default)
          else annotations[:default] = value
          end
          described = described.merge(annotations: annotations)
        end
        described
      end
    end
  end
end
