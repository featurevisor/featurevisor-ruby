# frozen_string_literal: true

module Featurevisor
  # Conditions this SDK can read. A comparison of a kind, with an operator, or with
  # a key it does not know was written for a newer release. Matching it anyway would
  # answer without that part, and not around such an answer would match everyone,
  # so its whole conditions block does not match instead, as conditions that fail to
  # parse do.
  #
  # Only shapes a newer release could write count. Segment keys, "*" and values that
  # are not objects keep the answers they have always had. Conditions are read with
  # symbol keys, as the SDK parses datafiles, and a package's readers are named by
  # symbols too.
  module Supported
    # Every operator the condition engine compares.
    OPERATORS = %w[
      equals notEquals exists notExists isNull notNull empty notEmpty
      greaterThan greaterThanOrEquals lessThan lessThanOrEquals
      contains notContains startsWith endsWith
      semverEquals semverNotEquals semverGreaterThan semverGreaterThanOrEquals semverLessThan semverLessThanOrEquals
      before after includes notIncludes includesAny notIncludesAny matches notMatches in notIn
    ].to_h { |name| [name, true] }.freeze

    # The keys each kind of comparison may have.
    ATTRIBUTE_KEYS = %i[attribute operator value valueFrom regexFlags].freeze
    VARIABLE_KEYS = %i[variable feature path operator value valueFrom regexFlags].freeze
    FEATURE_KEYS = %i[feature enabled variation].freeze
    # A package's reads, such as input, take these beside their own key.
    READER_KEYS = %i[operator value valueFrom regexFlags].freeze

    # What valueFrom reads, with the keys each source takes. A reader's key takes nothing beside it.
    SOURCES = {
      attribute: %i[attribute].freeze,
      variable: %i[variable path].freeze,
      feature: %i[feature variable path].freeze
    }.freeze
    NONE = [].freeze
    private_constant :ATTRIBUTE_KEYS, :VARIABLE_KEYS, :FEATURE_KEYS, :READER_KEYS, :SOURCES, :NONE

    # The first construct in conditions this SDK does not know, described for a
    # diagnostic, or nil when it knows them all. readers are the package reads a
    # caller answers, such as input, by symbol.
    def self.find_unsupported_condition(conditions, readers = nil)
      if conditions.is_a?(Array)
        index = 0
        while index < conditions.length
          item = conditions[index]
          index += 1
          if item.is_a?(Hash)
            size = item.size
            if size == 1
              # A group alone in its hash, the other common node, has nothing beside it,
              # so its members are checked without a call for the group.
              group = if item.key?(:and) then :and
                      elsif item.key?(:or) then :or
                      elsif item.key?(:not) then :not
                      end
              if group
                found = find_unsupported_condition(item[group], readers)
                return found if found

                next
              end
            elsif (size == 3 && item.key?(:value)) || size == 2
              # An attribute compared with a value, the most common leaf, or with
              # nothing, as exists is, is known without a call when it has only those
              # keys and its operator is known.
              if item.key?(:attribute) && item.key?(:operator)
                operator = item[:operator]
                next if !operator.is_a?(String) || OPERATORS.key?(operator)
              end
            end
          elsif !item.is_a?(Array)
            # Segment keys and other values that are not objects keep their answers.
            next
          end

          found = find_unsupported_condition(item, readers)
          return found if found
        end
        return nil
      end
      return nil unless conditions.is_a?(Hash)

      # A group alone in its hash, as at the root of most conditions, has nothing beside it.
      if conditions.size == 1
        group = if conditions.key?(:and) then :and
                elsif conditions.key?(:or) then :or
                elsif conditions.key?(:not) then :not
                end
        return find_unsupported_condition(conditions[group], readers) if group
      end

      # Comparisons first, as they are most of what conditions hold. Something beside a
      # group is unknown whichever is found first, only its description differs.
      own = nil
      if conditions.key?(:attribute)
        known = ATTRIBUTE_KEYS
        # The most common leaf counts the keys it may have, which costs a few lookups
        # rather than a walk of its keys. When those are all it has, it has no other.
        count = 1
        count += 1 if conditions.key?(:operator)
        count += 1 if conditions.key?(:value)
        count += 1 if conditions.key?(:valueFrom)
        count += 1 if conditions.key?(:regexFlags)
        counted = count == conditions.size
      elsif conditions.key?(:variable)
        known = VARIABLE_KEYS
      elsif conditions.key?(:feature)
        known = FEATURE_KEYS
      else
        group = if conditions.key?(:and) then :and
                elsif conditions.key?(:or) then :or
                elsif conditions.key?(:not) then :not
                end
        # A group here has something beside it, as one alone returned above.
        sorted_keys(conditions).each { |key| return "key #{key}" unless key == group } if group
        own = reader_key(conditions, readers)
        return "comparison #{sorted_keys(conditions).join(",")}" unless own

        known = READER_KEYS
      end
      sorted_keys(conditions).each { |key| return "key #{key}" unless known.include?(key) || key == own } unless counted
      operator = conditions[:operator]
      return "operator #{operator}" if operator.is_a?(String) && !OPERATORS.key?(operator)
      return nil unless conditions.key?(:valueFrom)

      source_is_known?(conditions[:valueFrom], readers) ? nil : "valueFrom #{source_keys(conditions[:valueFrom])}"
    end

    # The key of a leaf one of a package's readers answers. A package has few readers,
    # so walking them is cheaper than walking the leaf.
    def self.reader_key(leaf, readers)
      readers&.each_key { |name| return name if leaf.key?(name) }
      nil
    end

    # Whether a valueFrom names one source the SDK or a reader reads, as text, with
    # only the keys that source takes. { feature, variable } reads a feature's
    # variable, so feature decides first.
    def self.source_is_known?(read, readers)
      return false unless read.is_a?(Hash)

      source = if read.key?(:feature) then :feature
               elsif read.key?(:attribute) then :attribute
               elsif read.key?(:variable) then :variable
               else reader_key(read, readers)
               end
      return false unless source && read[source].is_a?(String)

      known = SOURCES[source] || NONE
      return false unless read.each_key.all? { |key| known.include?(key) || key == source }

      # A feature's source always names its variable.
      source != :feature || read[:variable].is_a?(String)
    end

    def self.source_keys(read)
      read.is_a?(Hash) ? sorted_keys(read).join(",") : ""
    end

    # A construct's keys in order of code points, since several languages keep no written order.
    def self.sorted_keys(hash)
      hash.keys.sort_by(&:to_s)
    end

    private_class_method :reader_key, :source_is_known?, :source_keys, :sorted_keys

    # The warning for conditions with a construct this SDK does not know. The entity's
    # key is left out when a package gives none, and the release when the datafile has none.
    def self.unsupported_diagnostic(entity_type, entity_key, construct, featurevisor_version)
      details = { entityType: entity_type.to_s }
      details[:entityKey] = entity_key.to_s unless entity_key.nil?
      details[:construct] = construct
      details[:featurevisorVersion] = featurevisor_version unless featurevisor_version.nil?
      {
        level: "warn",
        code: "condition_unsupported",
        message: "Conditions with #{construct} are newer than this SDK, so they do not match",
        details: details
      }
    end
  end

  private_constant :Supported
end
