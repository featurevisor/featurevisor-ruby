# frozen_string_literal: true

require "json"

module Featurevisor
  module Schemas
    # What a handle's members describe with an input: rules with every matching mutation applied, at every depth.
    module Views
      module_function

      # Applies a node's mutations whose conditions match the value at it, in the schema's
      # package evaluation. A node whose mutations cannot be applied stays as it is, since a
      # view describes a form and validating reports the failure. In a validation,
      # fail_closed, a condition that fails is raised instead, so the walk stops: the value
      # fails closed, and nothing words issues the caller never gets.
      def adjuster(match, resolver, fail_closed = false)
        lambda do |node, value|
          next node unless Engine.mutations?(node)

          begin
            matched = Engine.matching_mutations(node, value, match)
          rescue *Modules::CAUGHT
            raise if fail_closed

            next node
          end
          begin
            Engine.mutated_rules(node, matched, resolver)
          rescue StandardError
            node
          end
        end
      end

      def map_children(node)
        copy = node.dup
        copy[:properties] = node[:properties].to_h { |key, child| [key, yield(child, key.to_s, nil)] } if node[:properties].is_a?(Hash)
        copy[:items] = yield(node[:items], nil, "[]") if node[:items].is_a?(Hash)
        copy[:additionalProperties] = yield(node[:additionalProperties], nil, "*") if node[:additionalProperties].is_a?(Hash)
        copy[:oneOf] = node[:oneOf].map { |branch| yield(branch, nil, nil) } if node[:oneOf].is_a?(Array)
        copy
      end

      # A node's subtree for a value, with the matching mutations applied at every
      # node for the value there. References are inlined, so each use of a schema
      # resolves for its own value. Items and an open object's values resolve for
      # no value, since each is its own.
      def resolve_tree(node, value, adjust, resolver, seen = [])
        current = adjust.call(node, value)
        return current unless current.is_a?(Hash)

        key = current[:schema]
        unless key.is_a?(String)
          return map_children(current) do |child, name, many|
            child_value = many ? nil : (name ? (value.is_a?(Hash) ? value[name] : nil) : value)
            resolve_tree(child, child_value, adjust, resolver, seen)
          end
        end
        target = seen.include?(key) ? nil : resolver.node(key)
        return current unless target

        inner = resolve_tree(target, value, adjust, resolver, seen + [key])
        # The reference's own annotations win over the referenced schema's, as they do outside a view.
        inner.merge(annotations: (inner[:annotations] || {}).merge(current[:annotations] || {}))
      end

      # A copy of values with a value at a path, so the fields around it read as they will.
      def place(values, steps, value)
        return value if steps.empty?

        step = steps.first
        rest = steps[1..]
        case step.kind
        when :key
          copy = values.is_a?(Hash) ? values.dup : {}
          copy[step.key] = place(copy[step.key], rest, value)
          copy
        when :index
          list = values.is_a?(Array) ? values.dup : []
          list[step.index] = place(list[step.index], rest, value)
          list
        else values
        end
      end

      # Calls back with the input paths conditions read, in input and valueFrom, through every group.
      def inputs_of(conditions, &found)
        if conditions.is_a?(String)
          text = conditions.strip
          return unless text.start_with?("{", "[", "\"")

          conditions = begin
            JSON.parse(text, symbolize_names: true)
          rescue JSON::ParserError
            return
          end
        end
        return conditions.each { |item| inputs_of(item, &found) } if conditions.is_a?(Array)
        return unless conditions.is_a?(Hash)

        leaf = conditions.transform_keys(&:to_sym)
        found.call(leaf[:input]) if leaf[:input].is_a?(String)
        compared = leaf[:valueFrom].is_a?(Hash) ? leaf[:valueFrom].transform_keys(&:to_sym)[:input] : nil
        found.call(compared) if compared.is_a?(String)
        %i[and or not].each { |group| inputs_of(leaf[group], &found) }
      end

      # The fields, relative to a node, that the conditions of its mutations and
      # issues read, at any depth and through references, as field takes paths.
      def reads_of(node, resolver)
        reads = []
        join = ->(at, path) { at.empty? ? path : "#{at}.#{path}" }
        visit = lambda do |current, at, seen|
          next unless current.is_a?(Hash)

          [current[:mutations], current[:issues]].each do |list|
            next unless list.is_a?(Array)

            list.each do |entry|
              inputs_of(entry.is_a?(Hash) ? entry[:conditions] : nil) do |path|
                reads << join.call(at, path) unless reads.include?(join.call(at, path))
              end
            end
          end
          key = current[:schema]
          visit.call(resolver.node(key), at, seen + [key]) if key.is_a?(String) && !seen.include?(key)
          current[:properties].each { |name, child| visit.call(child, join.call(at, name.to_s), seen) } if current[:properties].is_a?(Hash)
          visit.call(current[:items], "#{at}[]", seen) if current.key?(:items)
          visit.call(current[:additionalProperties], join.call(at, "*"), seen) if current.key?(:additionalProperties)
          current[:oneOf].each { |branch| visit.call(branch, at, seen) } if current[:oneOf].is_a?(Array)
        end
        visit.call(node, "", [])
        reads
      end
    end

    # What a handle derives from its node: constraints, choices, what a field renders as, field order and annotations.
    module Derived
      module_function

      def non_null_branch(node, resolver)
        return node unless node[:oneOf].is_a?(Array)

        branches = node[:oneOf].filter_map { |branch| Engine.resolve_node(branch, resolver) }
                               .reject { |branch| branch.key?(:const) && branch[:const].nil? }
        branches.length == 1 ? branches.first : nil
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
        !values.nil? && values.any? { |value| Values.boolean?(value) } && values.all? { |value| Values.boolean?(value) || value.nil? }
      end

      def empty_fails?(rules, resolver)
        return false if rules[:type] == "boolean"
        return Values.number?(rules[:minItems]) && rules[:minItems].positive? if rules[:type] == "array"

        values = values_of(rules, resolver)
        !boolean_choice?(values) || !values.include?(false)
      end

      def constraints(node, required, resolver)
        resolved = Engine.resolve_node(node, resolver)
        rules = resolved && non_null_branch(resolved, resolver)
        is_required = required && !takes_null?(resolved, resolver) && (rules.nil? || empty_fails?(rules, resolver))
        return Constraints.new(required: is_required) if rules.nil?

        case rules[:type]
        when "string"
          Constraints.new(required: is_required, min_length: Values.number?(rules[:minLength]) ? rules[:minLength].to_i : nil,
                          max_length: Values.number?(rules[:maxLength]) ? rules[:maxLength].to_i : nil)
        when "integer", "number"
          Constraints.new(required: is_required, min: Values.number?(rules[:minimum]) ? rules[:minimum] : nil,
                          max: Values.number?(rules[:maximum]) ? rules[:maximum] : nil, step: rules[:type] == "integer" ? 1 : nil)
        else
          Constraints.new(required: is_required, multiple: rules[:type] == "array")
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
            path = "#{prefix}#{key}"
            found = yield(child, required.include?(key.to_s))
            result[path] = found unless found.nil?
            resolved = Engine.resolve_node(child, resolver)
            collect.call(resolved, "#{path}.", depth + 1) if object_node?(resolved)
          end
          way.pop
        end
        resolved = Engine.resolve_node(node, resolver)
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
        return resolved[:enum].map { |value| SchemaOption.build(value, Engine.option_entry(resolved, value)) } if resolved[:enum].is_a?(Array)
        return [SchemaOption.build(resolved[:const], branch ? Engine.annotations_of(node, resolver) : nil)] if resolved.key?(:const)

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
        properties = Engine.resolve_node(node, resolver)&.[](:properties)
        return [] unless properties.is_a?(Hash)

        keys = properties.keys.map(&:to_s)
        order = Engine.annotations_of(node, resolver)&.[](:order)
        first = (order.is_a?(Array) ? order : []).select { |key| keys.include?(key) }.uniq
        first + (keys - first).sort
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
        when "string" then { "date-time" => "date-time", "semver" => "version" }.fetch(resolved[:format], "text")
        when "array" then render_as(resolved[:items], resolver, depth + 1, way) == "select" ? "multiselect" : "list"
        when "integer", "number" then "number"
        when "boolean" then "boolean"
        else object_node?(resolved) ? "object" : nil
        end
      end
    end
  end
end
