# frozen_string_literal: true

require "json"

module Featurevisor
  module Schemas
    # What a handle derives from its node: constraints, choices, what a field renders as, field order and annotations.
    module Derived
      module_function

      def non_null_branch(node, resolver, value = Values::ABSENT)
        return node unless node[:oneOf].is_a?(Array)

        branches = node[:oneOf].filter_map { |branch| Engine.resolve_node(branch, resolver, value) }
                               .reject { |branch| branch.key?(:const) && branch[:const].nil? }
        branches.length == 1 ? branches.first : nil
      end

      # The branch that holds the rules of a nullable node, or nil for a node that is not one.
      def nullable_of(node, resolver, value = Values::ABSENT)
        node[:oneOf].is_a?(Array) ? non_null_branch(node, resolver, value) : nil
      end

      # The node a field's rules are read from: what it references, and a nullable one's other branch.
      def rules_of(node, resolver)
        resolved = Engine.resolve_node(node, resolver)
        resolved && non_null_branch(resolved, resolver)
      end

      def object_node?(node)
        node.is_a?(Hash) && (node[:type] == "object" || (!node.key?(:type) && node[:properties].is_a?(Hash)))
      end

      def takes_null?(node, resolver, depth = 0)
        resolved = Engine.resolve_node(node, resolver)
        return false if resolved.nil? || depth > 64
        return resolved[:const].nil? if resolved.key?(:const)
        return resolved[:enum].include?(nil) if resolved[:enum].is_a?(Array)

        resolved[:oneOf].is_a?(Array) && resolved[:oneOf].any? { |branch| takes_null?(branch, resolver, depth + 1) }
      end

      def boolean_choice?(values)
        # Booleans, null aside, with one answer, such as const: true for accepting terms. Two answers, true and false,
        # are a yes or no question, which no unticked box can answer.
        !values.nil? && values.any? { |value| Values.boolean?(value) } && values.all? { |value| Values.boolean?(value) || value.nil? } &&
          !(values.include?(true) && values.include?(false))
      end

      def empty_fails?(rules, resolver)
        return false if rules[:type] == "boolean"
        return Values.number?(rules[:minItems]) && rules[:minItems].positive? if rules[:type] == "array"

        values = values_of(rules, resolver)
        !boolean_choice?(values) || !values.include?(false)
      end

      # A number's min, max and step. An integer above an exclusive bound starts at the next one, and a
      # multiple at the next multiple, since a browser counts steps from min. A decimal has no next value, so
      # its exclusive bound stays.
      def range_of(rules)
        minimum, maximum, above, below, multiple = Engine.numbers_of(rules)
        integer = rules[:type] == "integer"
        unmultiple = multiple.nil? || multiple.zero?
        return { min: minimum, max: maximum }.compact if above.nil? && below.nil? && unmultiple && !integer

        step = integer ? (unmultiple ? 1 : multiple) : nil
        limit = lambda do |bound, exclusive, towards|
          limits = []
          limits << bound unless bound.nil?
          limits << (integer && Values.integer?(exclusive) ? exclusive + towards : exclusive) unless exclusive.nil?
          next nil if limits.empty?

          tightest = towards == 1 ? limits.max : limits.min
          next tightest if step.nil?

          steps = tightest.to_f / step.to_f
          (towards == 1 ? steps.ceil : steps.floor) * step
        end
        { min: limit.call(minimum, above, 1), max: limit.call(maximum, below, -1), step: step }.compact
      end

      def constraints(node, required, resolver)
        resolved = Engine.resolve_node(node, resolver)
        rules = resolved && non_null_branch(resolved, resolver)
        is_required = required && !takes_null?(resolved, resolver) && (rules.nil? || empty_fails?(rules, resolver))
        return FieldConstraints.new(required: is_required) if rules.nil?

        case rules[:type]
        when "string"
          FieldConstraints.new(required: is_required, min_length: Values.number?(rules[:minLength]) ? rules[:minLength].to_i : nil,
                          max_length: Values.number?(rules[:maxLength]) ? rules[:maxLength].to_i : nil)
        when "integer", "number"
          FieldConstraints.new(required: is_required, **range_of(rules))
        else
          list = rules[:type] == "array"
          FieldConstraints.new(required: is_required, multiple: list,
                               min_items: list && Values.number?(rules[:minItems]) ? rules[:minItems] : nil,
                               max_items: list && Values.number?(rules[:maxItems]) ? rules[:maxItems] : nil)
        end
      end

      # What the block finds for each field of an object, by dot path, with nested objects walked too.
      # Arrays stop here, since a row's handle has its own. The block gets the field's node and whether
      # the object around it requires it, and a field it finds nothing for is left out.
      def by_path(node, resolver)
        result = {}
        # The objects on the way to this one, so a schema that comes back to itself stops, while one
        # used by two fields, such as an address, is walked for each.
        way = []
        collect = lambda do |current, prefix, depth|
          next unless current[:properties].is_a?(Hash) && depth <= 64 && way.none? { |seen| seen.equal?(current) }

          way.push(current)
          required = current[:required].is_a?(Array) ? current[:required] : []
          current[:properties].each do |key, child|
            path = Paths.join_key(prefix, key)
            found = yield(child, required.include?(key.to_s))
            result[path] = found unless found.nil?
            resolved = rules_of(child, resolver)
            collect.call(resolved, path, depth + 1) if object_node?(resolved)
          end
          way.pop
        end
        resolved = rules_of(node, resolver)
        collect.call(resolved, "", 0) if object_node?(resolved)
        result
      end

      def field_constraints(node, resolver)
        by_path(node, resolver) { |child, required| constraints(child, required, resolver) }
      end

      # The nodes on the way are kept, so a loop stops while two branches naming one schema both count.
      def choices(node, resolver, branch = false, depth = 0, way = [])
        resolved = Engine.resolve_node(node, resolver)
        return nil if resolved.nil? || depth > 64 || way.any? { |seen| seen.equal?(resolved) }

        way += [resolved]
        return resolved[:enum].map { |value| Option.build(value, Engine.option_entry(resolved, value)) } if resolved[:enum].is_a?(Array)
        return [Option.build(resolved[:const], branch ? Engine.annotations_of(node, resolver) : nil)] if resolved.key?(:const)

        if resolved[:oneOf].is_a?(Array)
          # Only a list of choices gives its branches' annotations to the choices. Any other branch's are a field's.
          listed = Engine.const_list?(resolved, resolver)
          result = []
          resolved[:oneOf].each do |each|
            found = choices(each, resolver, listed, depth + 1, way)
            return nil if found.nil?

            found.each { |option| result << option unless result.any? { |other| Values.same?(other.value, option.value) } }
          end
          return result
        end
        return choices(resolved[:items], resolver, false, depth + 1, way) if resolved[:type] == "array" && resolved.key?(:items)

        nil
      end

      def values_of(node, resolver)
        choices(node, resolver)&.map(&:value)
      end

      def options(node, resolver)
        choices(node, resolver) || []
      end

      def field_options(node, resolver)
        by_path(node, resolver) { |child, _required| choices(child, resolver) }
      end

      # The keys of an object's fields, the ones its order lists first, then the rest in name order,
      # by code point, as every SDK orders them.
      def field_keys(node, resolver)
        resolved = rules_of(node, resolver)
        properties = resolved&.[](:properties)
        return [] unless properties.is_a?(Hash)

        keys = properties.keys.map(&:to_s)
        order = Engine.annotations_of(node, resolver)&.[](:order)
        order = resolved.dig(:annotations, :order) if order.nil? && resolved[:annotations].is_a?(Hash)
        first = (order.is_a?(Array) ? order : []).select { |key| keys.include?(key) }.uniq
        first + (keys - first).sort
      end

      # Whether an object takes keys its properties do not list: any, for one without properties.
      def allows_other_keys?(node, resolver)
        resolved = rules_of(node, resolver)
        return false unless resolved

        resolved[:additionalProperties] ? true : !resolved[:properties].is_a?(Hash)
      end

      def annotations(node, resolver)
        Engine.annotations_of(node, resolver) || {}
      end

      # What a node's rules say a field renders as, or nil for a oneOf of shapes.
      # The nodes on the way are kept, so a schema that comes back to itself, such as a list of such lists, stops.
      def render_as(node, resolver, depth = 0, way = [])
        resolved = Engine.resolve_node(node, resolver)
        return nil if resolved.nil? || depth > 64 || way.any? { |seen| seen.equal?(resolved) }

        way += [resolved]

        if resolved[:enum].is_a?(Array) || resolved.key?(:const) || Engine.const_list?(resolved, resolver)
          return boolean_choice?(values_of(resolved, resolver)) ? "boolean" : "select"
        end
        if resolved[:oneOf].is_a?(Array)
          # A nullable field is what its other branch is.
          rules = non_null_branch(resolved, resolver)
          return rules && render_as(rules, resolver, depth + 1, way)
        end
        case resolved[:type]
        when "string" then { "date" => "date", "date-time" => "date-time", "semver" => "version" }.fetch(resolved[:format], "text")
        when "array" then render_as(resolved[:items], resolver, depth + 1, way) == "select" ? "multiselect" : "list"
        when "integer", "number" then "number"
        when "boolean" then "boolean"
        else object_node?(resolved) ? "object" : nil
        end
      end
    end
  end
end
