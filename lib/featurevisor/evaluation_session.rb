# frozen_string_literal: true

require "date"

module Featurevisor
  class RequirementError < StandardError; end
  class RequirementCycleError < RequirementError; end

  # One evaluation owns its prerequisite stack and completed prerequisite values.
  #
  # A completed dependency read is remembered for the rest of the public evaluation, by
  # its purpose, its identity and its requester, with the inputs it was read with: the
  # effective context as a copy, the sticky maps and the datafile by identity, and the
  # instance's and the child's generations. A later read with the same inputs answers
  # from it, and runs no module phase again. The context is copied once per session and
  # compared with each read's in C, through eql?, which compares hashes in any key order,
  # tells symbol keys from text keys and integers from floats, and is never fooled by a
  # change made in place, since the copy is the session's own. What eql? cannot tell
  # apart, 0.0 from -0.0, a Time's offset and a Date from a DateTime at the same moment,
  # is compared beside it. Any other object, such as a Struct, is compared by identity
  # and its own eql?, so a change made inside it in place is not seen. A context of more
  # than 10,000 values, counting every entry of its hashes and item of its lists, or
  # nested more than 64 deep, cyclic ones among them, is not remembered, so its reads are
  # evaluated each time: walking it on every read would cost more than reading again. The
  # bound is checked by sizes before anything is walked.
  class EvaluationSession
    MAX_DEPTH = 64
    MAX_VALUES = 10_000
    MINIMAL_KEYS = %i[type feature_key variable_key reason enabled variation_value variable_value __featurevisor_decoded_json].freeze
    private_constant :MAX_DEPTH, :MAX_VALUES, :MINIMAL_KEYS

    # A context too deep to remember, or a value a remembered result cannot hold.
    class Unremembered < StandardError; end
    private_constant :Unremembered

    # The session's copy of a context, with what eql? cannot see: each 0.0, Time and Date
    # with its path, sign, offset or class.
    Snapshot = Struct.new(:context, :extras)
    # What a dependency read was given.
    Input = Struct.new(:snapshot, :sticky, :sticky_variables, :generation, :child_generation, :datafile)
    Entry = Struct.new(:input, :value)
    private_constant :Snapshot, :Input, :Entry

    def initialize
      @root = nil
      @root_current = nil
      @active = nil
      @memo = nil
      @segments = nil
      @snapshot = nil
      @unremembered = nil
    end

    def dependency_of
      @active ? @active.last&.dig(:current) : @root_current
    end

    def update_current(options)
      current = dependency_of
      return if current && current[:type] == options[:type] &&
                current[:feature_key] == options[:feature_key] && current[:variable_key] == options[:variable_key]

      identity = identity_of(options)
      if @active
        @active.last[:current] = identity
      else
        @root_current = identity
      end
    end

    # Starts the session's root, as run does around a block, for an evaluation that makes its session only when
    # a condition or a read asks for it. finish ends it.
    def begin_root(options)
      @root = @root_current = identity_of(options)
    end

    def finish
      clear
    end

    def run(options, prerequisite: false)
      # A root needs its original and redirected identities, but no dependency
      # stack, memo or snapshot until a handoff is actually reached.
      if !@root && !@active && !prerequisite
        @root = @root_current = identity_of(options)
        begin
          return yield
        ensure
          clear
        end
      end

      @active ||= @root ? [{ identity: @root, current: @root_current }] : []
      identity = identity_of(options)
      raise RequirementCycleError, "Circular evaluation requirement" if @active.any? { |frame| frame[:identity] == identity || frame[:current] == identity }
      raise RequirementError, "Evaluation dependency depth exceeded" if @active.length + (@segments&.length || 0) > 256

      requester = dependency_of
      borrowed = options[:dependency_purpose] == "composition"
      key = input = nil
      if prerequisite
        key = [options[:dependency_purpose], identity, requester]
        input = input_of(options)
        entries = input && @memo&.[](key)
        entries&.each { |entry| return entry.value if same_input?(entry.input, input) }
      end

      @active << { identity: identity, current: identity }
      begin
        result = yield
        if prerequisite && options[:__featurevisor_project_variable]
          result = options[:__featurevisor_project_variable].call(result)
        end
        # Remembered only when nothing it was read with changed while it was read.
        if input && (current = input_of(options)) && same_input?(input, current)
          store(key, input, result, borrowed)
        end
        result
      rescue *Modules::CAUGHT
        @pending_error = { identity: identity, requester: requester, key: key, input: input }
        raise
      ensure
        @active.pop
        clear if @active.empty?
      end
    end

    def segment(key)
      @segments ||= []
      raise RequirementCycleError, "Circular dependency" if @segments.include?(key)
      active_length = @active ? @active.length : (@root ? 1 : 0)
      raise RequirementError, "Evaluation dependency depth exceeded" if @segments.length + [active_length - 1, 0].max >= 256
      @segments << key
      begin
        yield
      ensure
        @segments.pop
      end
    end

    # Remembers the error evaluation of a dependency read that failed, when nothing it was
    # read with changed meanwhile.
    def remember(options, result)
      return unless options[:__featurevisor_prerequisite]

      pending = @pending_error
      @pending_error = nil
      return unless pending && pending[:input] && pending[:identity] == identity_of(options) && pending[:requester] == dependency_of

      current = input_of(options)
      return unless current && same_input?(pending[:input], current)

      store(pending[:key], pending[:input], result, options[:dependency_purpose] == "composition")
    end

    private

    def clear
      @root = @root_current = nil
      @active&.clear
      @memo&.clear
      @segments&.clear
      @active = nil
      @pending_error = nil
      @snapshot = @unremembered = nil
    end

    def identity_of(options)
      identity = {}
      identity[:type] = options[:type] unless options[:type].nil?
      identity[:feature_key] = options[:feature_key] unless options[:feature_key].nil?
      identity[:variable_key] = options[:variable_key] unless options[:variable_key].nil?
      # A package's entry, such as a schema, whose conditions read features and variables.
      identity[:key] = options[:__featurevisor_entry_key] unless options[:__featurevisor_entry_key].nil?
      identity
    end

    # A read's inputs, or nil for a context that cannot be remembered.
    def input_of(options)
      snapshot = snapshot_of(options[:context])
      return nil unless snapshot

      Input.new(snapshot, options[:sticky], options[:sticky_variables],
                options[:__featurevisor_generation]&.call, options[:__featurevisor_child_generation]&.call,
                options[:datafile])
    end

    # The session's copy of a context: the last one, while the context still equals it, and
    # otherwise a new one, so a session copies a context once however many reads it makes.
    def snapshot_of(context)
      current = @snapshot
      return current if current && same_context?(current, context)
      # A context found too large or too deep is not walked again in the session.
      return nil if !@unremembered.nil? && @unremembered.equal?(context)

      extras = []
      @snapshot = Snapshot.new(copy(context, extras, [], 0, [0]), extras.empty? ? nil : extras)
    rescue Unremembered
      @unremembered = context
      @snapshot = nil
    end

    def same_input?(first, second)
      first.generation == second.generation && first.child_generation == second.child_generation &&
        first.datafile.equal?(second.datafile) && first.sticky.equal?(second.sticky) &&
        first.sticky_variables.equal?(second.sticky_variables) &&
        (first.snapshot.equal?(second.snapshot) || same_context?(first.snapshot, second.snapshot.context))
    end

    # Whether a context holds what a snapshot holds: eql? in C, then each value eql? cannot see.
    def same_context?(snapshot, context)
      return false unless snapshot.context.eql?(context)

      extras = snapshot.extras
      return true if extras.nil?

      extras.all? do |path, kind, expected|
        value = path.reduce(context) { |node, step| node[step] }
        case kind
        when :zero then value.is_a?(Float) && (1.0 / value).negative? == expected
        when :offset then value.utc_offset == expected
        else value.class == expected.first && (value.respond_to?(:offset) ? value.offset : nil) == expected.last
        end
      end
    end

    # A copy of a context, its hashes, arrays and mutable strings the session's own, so a
    # change made to the context in place is seen. Everything else is kept as it is. count
    # holds the values counted so far, each container's size added before it is walked.
    def copy(value, extras, path, depth, count)
      case value
      when Hash
        raise Unremembered if depth >= MAX_DEPTH || (count[0] += value.size) > MAX_VALUES

        # Keys compared by identity stay so, as the context's own keys.
        copied = value.compare_by_identity? ? {}.compare_by_identity : {}
        value.each_pair do |key, item|
          # Values that need nothing beside them are copied here, without a call each.
          copied[key] = case item
                        when Integer, Symbol, nil, true, false then item
                        when String then item.frozen? ? item : item.dup
                        else
                          path.push(key)
                          made = copy(item, extras, path, depth + 1, count)
                          path.pop
                          made
                        end
        end
        copied
      when Array
        raise Unremembered if depth >= MAX_DEPTH || (count[0] += value.length) > MAX_VALUES

        # A list of integers alone, as ids often are, or of floats none of which is zero, is
        # checked in C and shared until written, so comparing it costs nothing.
        return Array.new(value) if value.all?(Integer) || (value.all?(Float) && !value.include?(0.0))
        # A list of text alone, such as tags, is copied in one pass, its frozen strings shared.
        return value.map { |item| item.frozen? ? item : item.dup } if value.all?(String)

        copied = Array.new(value.length)
        value.each_with_index do |item, index|
          copied[index] = case item
                          when Integer, Symbol, nil, true, false then item
                          when String then item.frozen? ? item : item.dup
                          else
                            path.push(index)
                            made = copy(item, extras, path, depth + 1, count)
                            path.pop
                            made
                          end
        end
        copied
      when String then value.frozen? ? value : value.dup
      when Float
        extras << [path.dup, :zero, (1.0 / value).negative?] if value.zero?
        value
      when Date
        # A Date and a DateTime at the same moment are eql?, and so are two DateTimes in different offsets.
        extras << [path.dup, :date, [value.class, value.respond_to?(:offset) ? value.offset : nil]]
        value
      else
        # A Time, and what reads as one, keeps its moment however it is changed in place, but not its offset.
        extras << [path.dup, :offset, value.utc_offset] if value.is_a?(Time)
        value
      end
    end

    def store(key, input, result, borrowed)
      minimal = minimal_result(result, borrowed)
      ((@memo ||= {})[key] ||= []) << Entry.new(input, minimal) if minimal
    end

    # What a dependency's requester reads of its result, as the session's own copy unless
    # borrowed, or nil for a result holding a value that is not JSON's.
    def minimal_result(result, borrowed = false)
      return nil unless result.is_a?(Hash)

      value = result.select { |key, _| MINIMAL_KEYS.include?(key) }
      value[:variation] = { value: result[:variation][:value] } if result[:variation].is_a?(Hash)
      value[:variable_schema] = { type: result[:variable_schema][:type] } if result[:variable_schema].is_a?(Hash)
      if result[:variable].is_a?(Hash)
        value[:variable] = { type: result[:variable][:type] }
        value[:variable][:compose] = true if result[:variable][:compose]
      end
      return value if borrowed

      owned(value, 0)
    rescue Unremembered
      nil
    end

    def owned(value, depth)
      case value
      when Hash
        raise Unremembered if depth > MAX_DEPTH

        value.each_with_object({}) do |(key, item), copied|
          raise Unremembered unless key.is_a?(String) || key.is_a?(Symbol)

          copied[key] = owned(item, depth + 1)
        end
      when Array
        raise Unremembered if depth > MAX_DEPTH

        value.map { |item| owned(item, depth + 1) }
      when String then value.frozen? ? value : value.dup
      when Integer, Float, Symbol, nil, true, false then value
      else raise Unremembered
      end
    end
  end
end
