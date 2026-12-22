# frozen_string_literal: true

require "set"

module Featurevisor
  module Schemas
    # A oneOf whose branches are objects told apart by one field, which holds another constant in each, as one
    # object for a value: the shared fields with those of the branch the value says it is.
    module Variants
      # The field that tells the branches apart, such as method, and each branch with its constant.
      Found = Struct.new(:key, :branches)
      Branch = Struct.new(:node, :value)
      # What a oneOf makes of its branches in one edition of the schemas, since they and their fields can reference
      # any of them, and each variant settled, by branch index.
      Known = Struct.new(:edition, :found, :settled, :names)
      ABSENT = Values::ABSENT

      module_function

      def fields_of(node)
        node[:properties].is_a?(Hash) ? node[:properties] : {}
      end

      # The constant a branch's field holds, or ABSENT for a field that holds no one text, number or boolean.
      def constant_at(branch, key, resolver)
        field = fields_of(branch)[key]
        followed = field && Engine.follow_node(field, resolver)
        return ABSENT unless followed&.key?(:const)

        value = followed[:const]
        value.nil? || value.is_a?(Hash) || value.is_a?(Array) ? ABSENT : value
      end

      def find(nodes, resolver)
        branches = nodes.select { |node| node.is_a?(Hash) && node[:properties].is_a?(Hash) && (node[:type].nil? || node[:type] == "object") }
        return nil if branches.length < 2 || branches.length != nodes.length

        # In name order, so every SDK finds the same one. Lint refuses a second.
        fields_of(branches.first).keys.sort_by(&:to_s).each do |key|
          values = branches.map { |branch| constant_at(branch, key, resolver) }
          distinct = values.each_with_index.all? do |value, index|
            !value.equal?(ABSENT) && values.index { |other| !other.equal?(ABSENT) && Values.same?(other, value) } == index
          end
          return Found.new(key.to_s, branches.each_with_index.map { |node, index| Branch.new(node, values[index]) }) if distinct
        end
        nil
      end

      def known_of(node, resolver)
        return nil unless node[:oneOf].is_a?(Array)

        # Read before the schemas are, so what an older one says is never kept as the newer edition's.
        edition = resolver.edition
        entry = resolver.kept(node, :variants)
        return entry if entry && entry.edition == edition

        nodes = node[:oneOf].map { |branch| Engine.follow_node(branch, resolver) }
        # A branch that is the node itself would be a variant of itself without end, which lint refuses.
        return nil if nodes.any? { |each| each.equal?(node) }

        found = find(nodes, resolver)
        # The names of every branch's fields as text, the keys of the values asked about.
        names = found ? found.branches.flat_map { |branch| fields_of(branch.node).keys.map(&:to_s) }.to_set : nil
        resolver.keep(node, :variants, Known.new(edition, found, {}, names))
      end

      # The variants a node has, or nil for one that has none.
      def variants_of(node, resolver)
        known_of(node, resolver)&.found
      end

      # The branch a value says it is, or -1 while its field is missing or holds no branch's constant.
      def chosen(found, value)
        given = Values.child_of(value, found.key)
        found.branches.index { |branch| Values.same?(branch.value, given) } || -1
      end

      # The field that tells the variants apart, as a form offers it: a choice of every variant, with what
      # each branch's annotations say about it, under what the node itself says of the field beside its oneOf.
      def choice_of(node, found, resolver)
        key = found.key.to_sym
        shared = fields_of(node)[key]
        return shared if shared.is_a?(Hash) && (shared.key?(:schema) || shared.key?(:enum))

        options = {}
        found.branches.each_with_index do |branch, index|
          said = (Engine.annotations_of(node[:oneOf][index], resolver) || {}).reject { |name, _| name == :order }
          options[(branch.value.is_a?(String) ? branch.value : Values.stringify(branch.value)).to_sym] = said unless said.empty?
        end
        own = shared.is_a?(Hash) ? shared : {}
        # Followed, since a reference left in would lead to the first branch's constant for every branch.
        first = fields_of(found.branches.first.node)[key]
        rules = Engine.follow_node(first, resolver) || {}
        messages = (rules[:messages] || {}).merge(first[:messages] || {})
        choice = rules.merge(messages: messages).merge(own).merge(
          enum: found.branches.map(&:value),
          annotations: { options: options }.merge(own[:annotations] || {})
        )
        choice.delete(:const)
        choice
      end

      # A node with one of its branches, or none, as one object: the shared fields, then the branch's own.
      def settle(node, found, index, resolver)
        branch = index == -1 ? {} : found.branches[index].node
        listed = ->(first, second) { (first.is_a?(Array) ? first : []) + (second.is_a?(Array) ? second : []) }
        maps = ->(keyword) { (node[keyword] || {}).merge(branch[keyword] || {}) }
        order = listed.call(node.dig(:annotations, :order), branch.dig(:annotations, :order))
        required = listed.call([found.key], listed.call(node[:required], branch[:required])).uniq
        settled = {
          type: "object",
          properties: maps.call(:properties).merge(found.key.to_sym => choice_of(node, found, resolver)),
          required: required,
          annotations: (node[:annotations] || {}).merge(order.empty? ? {} : { order: order })
        }
        # Nobody can say which keys are extra before a variant is chosen.
        additional = index == -1 ? true : (branch[:additionalProperties].nil? ? node[:additionalProperties] : branch[:additionalProperties])
        settled[:additionalProperties] = additional unless additional.nil?
        settled[:dependentRequired] = maps.call(:dependentRequired) if node[:dependentRequired] || branch[:dependentRequired]
        # The node's own messages, mutations and issues apply around its variants, and a branch's inside it.
        %i[oneOf messages issues].each { |keyword| settled[keyword] = branch[keyword] unless branch[keyword].nil? }
        if branch[:mutations].is_a?(Array)
          shared = listed.call([found.key], node[:required])
          settled[:mutations] = branch[:mutations].map do |mutation|
            mutation.merge(operations: mutation[:operations].map { |each| beside(each, node, shared) })
          end
        end
        settled
      end

      # A branch's operation on the variant it is part of. One that sets or removes a whole list or map of
      # the branch's, such as its required, leaves what the node shares in place, and says which keys are its own.
      def beside(operation, node, required)
        path = operation[:path]
        op = operation[:op]
        return operation unless path.is_a?(Array) && path.length == 1 && %w[set remove].include?(op)

        keyword = path.first
        value = operation[:value]
        case keyword
        when "required"
          { op: "set", path: path, value: required + (value.is_a?(Array) ? value : []), own: value.is_a?(Array) ? value : [] }
        when "properties", "dependentRequired"
          { op: "set", path: path, value: (node[keyword.to_sym] || {}).merge(value.is_a?(Hash) ? value : {}),
            own: value.is_a?(Hash) ? value.keys.map(&:to_s) : [] }
        else operation
        end
      end

      # A node with variants as one object for a value: its shared fields with those of the variant the value
      # says it is, and with none of any variant before it says. nil for a node without variants. The same
      # object each time, so what is compiled from it is kept.
      def variant_for(node, value, resolver)
        return nil unless node[:oneOf].is_a?(Array)

        entry = known_of(node, resolver)
        return nil unless entry&.found

        settled_at(node, entry, chosen(entry.found, value), resolver)
      end

      # The first variant that has a field the variants do not share, for a path no value has chosen one for.
      def variant_with(node, key, resolver)
        entry = known_of(node, resolver)
        return nil unless entry&.found

        name = key.to_sym
        index = entry.found.branches.index { |branch| fields_of(branch.node).key?(name) } || -1
        settled_at(node, entry, index, resolver)
      end

      # The variants no value has chosen, whose additionalProperties says only that nobody can tell an extra key yet,
      # not that any key is a field.
      UNCHOSEN = ObjectSpace::WeakMap.new
      SETTLING = Mutex.new
      private_constant :SETTLING

      def unchosen?(node)
        UNCHOSEN.key?(node)
      end

      def settled_at(node, entry, index, resolver)
        settled = entry.settled[index]
        return settled if settled

        # Two threads may settle one variant, and the first to store it wins, so every caller gets the same object.
        made = settle(node, entry.found, index, resolver)
        UNCHOSEN[made] = true if index == -1
        SETTLING.synchronize { entry.settled[index] ||= made }
      end

      # Whether a field belongs to one of a node's variants, rather than to them all.
      def of_variant?(node, key, resolver)
        names = known_of(node, resolver)&.names
        !names.nil? && names.include?(key.to_s)
      end

      # The fields a value holds that belong only to variants it is not, such as a card's on a bank transfer.
      def stray_fields(node, value, resolver)
        return [] unless variants_of(node, resolver) && value.is_a?(Hash)

        own = fields_of(variant_for(node, value, resolver)).keys.map(&:to_s)
        value.keys.select { |key| !own.include?(key) && of_variant?(node, key, resolver) }
      end
    end
  end
end
