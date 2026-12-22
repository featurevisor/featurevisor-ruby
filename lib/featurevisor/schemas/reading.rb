# frozen_string_literal: true

module Featurevisor
  module Schemas
    # Reads a value as a schema's rules see it, which is also what a form sends:
    #
    # - a field that is excluded is not there,
    # - a field whose node says blank: absent is not there when it holds null, NaN, or text that is empty or
    #   all white space,
    # - text whose node says trim: true has no white space around it,
    # - a field of a variant that the value does not say it is is not there.
    #
    # Only a field can be absent, so the value itself and a list's items never are. What nothing changes is
    # shared with the value given, which is never changed. Under a oneOf, a value is read as the one branch
    # that takes its kind says, and is left as given where several take it, until judging it says which one
    # did, for settled.
    #
    # A node's mutations match the value as it is read, and can change how it is read, so the two are settled
    # together: each round reads the value given under the mutations that matched the round before, until the
    # same ones match. Lint refuses a field whose exclusion depends on itself, which is all that could keep
    # them from settling, and one round per mutation is then enough.
    class Reading
      ABSENT = Values::ABSENT

      # Whether a node's own keywords change how a value is read.
      def self.reads_differently?(node)
        node.key?(:excluded) || node[:blank] == "absent" || node[:trim] == true
      end

      # Whether a value is read otherwise than as given anywhere under a node, or can be once a mutation
      # matches, so a schema that never does costs nothing more.
      def self.reads_input?(node, resolver)
        holds = lambda do |value|
          if value.is_a?(Array) then value.any?(&holds)
          else value.is_a?(Hash) && (reads_differently?(value) || value.each_value.any?(&holds))
          end
        end
        Views.some_node(node, resolver, lambda do |each|
          reads_differently?(each) || has_object_field?(each, resolver) || !Variants.variants_of(each, resolver).nil? ||
            Views.writes_of(each, resolver).any? { |write| holds.call(write.written.part) }
        end)
      end

      # Whether a field holds an object: its own, a schema's it references, one with variants or a nullable one's.
      def self.holds_object?(field, resolver)
        node = Engine.resolve_node(field, resolver)
        return false unless node.is_a?(Hash)

        Derived.object_node?(node) ||
          (node = Derived.non_null_branch(node, resolver)).is_a?(Hash) && Derived.object_node?(node)
      end

      # Whether a node has a field that holds an object, which is absent when it is left with no values.
      def self.has_object_field?(node, resolver)
        properties = node[:properties]
        properties.is_a?(Hash) && properties.each_value.any? { |field| holds_object?(field, resolver) }
      end

      # Whether a value says nothing was entered: null, NaN, or text that is empty or all white space.
      def self.blank?(value)
        value.nil? || (value.is_a?(String) ? Values.blank_text?(value) : value.is_a?(Float) && value.nan?)
      end

      # With keep_excluded, excluded fields and those of variants the value is not stay, so what is left out is only
      # what holds no value, as a saved record is judged.
      def initialize(adjust, resolver, keep_excluded = false)
        @adjust = adjust
        @resolver = resolver
        @keep_excluded = keep_excluded
        # A value that nests through references is read once for each schema it meets, however many rounds
        # the nodes around it take.
        @known = nil
        # By the oneOf and the value, the branch that took it and how that branch read it.
        @taken = nil
        @differs = false
        @settling = false
      end

      # The value as a node's rules see it, sharing what it leaves unchanged.
      def read(node, value, depth = 0)
        return value if value.nil? || value.equal?(ABSENT)
        # Text, a number or a boolean under a node with no reference, no oneOf and no mutations reads as given, or trimmed.
        if !value.is_a?(Hash) && !value.is_a?(Array) && node.is_a?(Hash) && !node.key?(:schema) && !node.key?(:oneOf) && !node.key?(:mutations)
          return node[:trim] == true && value.is_a?(String) ? Values.trim(value) : value
        end
        # It was read before it was judged, so the mutations that match it now are those that did.
        return under(@adjust.call(node, value), value, depth) if @settling

        rounds = node.is_a?(Hash) && node[:mutations].is_a?(Array) ? node[:mutations].length : 0
        rules = @adjust.call(node, value)
        rounds.times do
          found = under(rules, value, depth)
          return found if Values.same_read?(found, value)

          following = @adjust.call(node, found)
          return found if following.equal?(rules)

          rules = following
        end
        under(rules, value, depth)
      end

      # Whether the field at a path from a node, or one it sits in, is excluded, for a value already read.
      def excludes?(node, path, value)
        current = node
        at = value
        path.each do |part|
          rules = @adjust.call(current, at)
          depth = 0
          while rules.is_a?(Hash) && rules[:schema].is_a?(String) && depth < Engine::MAX_REFERENCE_DEPTH
            rules = @adjust.call(Engine.reference_of(rules, @resolver), at)
            depth += 1
          end
          properties = Engine.child(Engine.resolve_node(rules, @resolver, at), :properties)
          current = Engine.child(properties, part.to_sym)
          # Neither an excluded field applies, nor one of a variant the value does not say it is.
          return true if excluded?(current)
          return true if current.nil? && rules.is_a?(Hash) && Variants.of_variant?(rules, part, @resolver)

          at = Values.child_of(at, part)
        end
        false
      end

      # Notes the branch that took a value under a oneOf its kind could not choose from, and the value as that
      # branch read it.
      def took(node, value, branch, read)
        taken_by(node, value)[value] = [branch, read]
        @differs ||= !Values.same_read?(read, value)
      end

      # What validating answers with: a value already read and judged, with each branch noted reading its part.
      def settled(node, value)
        return value unless @differs

        @known = nil
        @settling = true
        begin
          read(node, value)
        ensure
          @settling = false
          @known = nil
        end
      end

      private

      # Where the branch that took a value is noted: a list or an object by itself, and text by what it says.
      def taken_by(node, value)
        both = ((@taken ||= {}.compare_by_identity)[node] ||= [{}.compare_by_identity, {}])
        value.is_a?(Hash) || value.is_a?(Array) ? both.first : both.last
      end

      # Whether a node is left out of its object, whatever its value is.
      def excluded?(node)
        node.is_a?(Hash) && node[:excluded] == true
      end

      def follow(reference, value, depth)
        target = Engine.reference_of(reference, @resolver)
        # Validating fails closed at the same depth, so nothing past it needs reading.
        return value if target.nil? || depth >= Engine::MAX_REFERENCE_DEPTH
        return read(target, value, depth + 1) unless value.is_a?(Hash) || value.is_a?(Array)

        by_node = ((@known ||= {}.compare_by_identity)[value] ||= {}.compare_by_identity)
        by_node[target] = read(target, value, depth + 1) unless by_node.key?(target)
        by_node[target]
      end

      def fields_of(node, value, depth)
        properties = Engine.named_fields(node[:properties], @resolver)
        additional = node[:additionalProperties]
        copy = nil
        empty = nil
        value.each do |key, given|
          field = properties.fetch(key, additional)
          next unless field.is_a?(Hash)

          # Whether the value is blank is asked before the field's node is resolved for what it says of blank.
          absent = (!@keep_excluded && field[:excluded] == true) || (Reading.blank?(given) && Engine.child(Engine.resolve_node(field, @resolver), :blank) == "absent")
          found = absent ? nil : read(field, given, depth)
          (empty ||= []) << key if !absent && properties.key?(key) && found.is_a?(Hash) && found.empty? && Reading.holds_object?(field, @resolver)
          next if !absent && Values.same_read?(found, given)

          copy ||= value.dup
          if absent then copy.delete(key)
          else copy[key] = found
          end
        end
        untouched = empty && not_asked_for(node, copy || value, empty)
        if untouched && !untouched.empty?
          copy ||= value.dup
          untouched.each { |key| copy.delete(key) }
        end
        copy || value
      end

      # Of an object's keys whose own object holds nothing, as a form's untouched group does, those that nothing
      # asks for, which are not there. One that is asked for is there, and so can bring others in turn.
      def not_asked_for(node, value, empty)
        held = value.reject { |key, _| empty.include?(key) }
        left = empty
        until left.empty?
          required = Engine.required_keys(node, held)
          asked, left = left.partition { |key| required.key?(key) }
          break if asked.empty?

          asked.each { |key| held[key] = value[key] }
        end
        left
      end

      def under(node, value, depth)
        return value unless node.is_a?(Hash)
        return follow(node, value, depth) if node[:schema].is_a?(String)

        variant = Variants.variant_for(node, value, @resolver)
        if variant
          # Fields of a variant the value is not are left over from another choice, as an excluded one is.
          stray = @keep_excluded ? [] : Variants.stray_fields(node, value, @resolver)
          own = value
          unless stray.empty?
            own = value.dup
            stray.each { |key| own.delete(key) }
          end
          return read(variant, own, depth)
        end
        if node[:oneOf].is_a?(Array)
          branch = Engine.sole_branch(node, value, @resolver)
          return read(branch, value, depth) unless branch.nil?

          took = @settling ? taken_by(node, value)[value] : nil
          return took ? read(took[0], took[1], depth) : value
        end
        return node[:trim] == true ? Values.trim(value) : value if value.is_a?(String)

        if value.is_a?(Array)
          return value unless node[:items].is_a?(Hash)

          items = value.map { |item| read(node[:items], item, depth) }
          return items.each_with_index.all? { |item, index| Values.same_read?(item, value[index]) } ? value : items
        end
        value.is_a?(Hash) ? fields_of(node, value, depth) : value
      end
    end
  end
end
