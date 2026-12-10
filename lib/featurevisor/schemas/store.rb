# frozen_string_literal: true

require "json"

module Featurevisor
  module Schemas
    # What a Schemas instance reads through its Featurevisor instance: the module
    # API, and schemas compiled by the entry the datafile holds, so a datafile that
    # changes one compiles it again and references resolve at call time.
    class Store
      SECTION = "schemas"
      NAME = "@featurevisor/schemas"
      # The object ids of Featurevisor instances whose schemas module holds the
      # package's name, which only one module on an instance can. Ids, not
      # instances, so an instance nobody closes is still collected.
      NAMED = {}
      NAMED_MUTEX = Mutex.new
      # Compiled validators and mutated rules held at most, before they are dropped to be made again.
      CACHE_LIMIT = 4096
      # The items of an array without items, which are strings, as one object, so its validator is kept.
      STRING_ITEMS = { type: "string" }.freeze

      attr_reader :f, :api

      def initialize(f)
        unless f.respond_to?(:add_module)
          raise ArgumentError, "Featurevisor::Schemas takes the instance create_featurevisor returns, not a child. " \
                               "Pass a child's context to validate instead."
        end

        @f = f
        @mutex = Mutex.new
        @compiled = {}.compare_by_identity
        @mutated = {}.compare_by_identity
        @compiled_before = {}.compare_by_identity
        @mutated_before = {}.compare_by_identity
        @unlisten = f.on("datafile_set", ->(_details) { @mutex.synchronize { rotate_caches } })
        @reported = {}
        @reported_revision = nil
        @context_changes = 0
        @context_unlisten = nil
        @listen_mutex = Mutex.new
        @closed = false
        captured = nil
        takes_name = NAMED_MUTEX.synchronize { NAMED.key?(f.object_id) ? false : (NAMED[f.object_id] = true) }
        # A module without evaluation hooks costs evaluations nothing.
        remove = f.add_module({ name: takes_name ? NAME : nil, setup: ->(api) { captured = api } }.compact)
        if remove.nil? && takes_name
          # A module of the same name was added by hand.
          NAMED_MUTEX.synchronize { NAMED.delete(f.object_id) }
          takes_name = false
          remove = f.add_module({ setup: ->(api) { captured = api } })
        end
        @holds_name = takes_name
        @remove = remove
        unless captured.is_a?(Hash) && captured[:get_entry] && captured[:evaluate]
          close
          raise ArgumentError, "featurevisor-schemas needs a featurevisor gem whose modules can read datafile sections"
        end
        # Validations answer through every module phase since the evaluation contract, which
        # renamed the earlier evaluate to read, so a gem from before has no read.
        unless captured[:read]
          close
          raise ArgumentError, "featurevisor-schemas needs a featurevisor gem whose modules answer package evaluations, " \
                               "the release published with it or later"
        end
        @api = captured
      end

      def close
        @closed = true
        @unlisten&.call
        @unlisten = nil
        stops = @listen_mutex.synchronize { @context_unlisten.tap { @context_unlisten = nil } }
        stops&.each(&:call)
        @remove&.call
        @remove = nil
        NAMED_MUTEX.synchronize { NAMED.delete(@f.object_id) } if @holds_name
        @holds_name = false
      end

      def entry(key)
        value = @api[:get_entry].call(SECTION, key)
        value.is_a?(Hash) ? value : nil
      end

      def keys
        @api[:get_entry_keys].call(SECTION).sort
      end

      # What changes when the schema does, through the schemas it references too, since its hash covers them.
      def version(key)
        node = entry(key)
        node && (node[:hash] || node.object_id)
      end

      # A schema's node, without compiling it, for what reads a node: references, annotations and messages.
      def node(key)
        entry(key)
      end

      # The schema's node and validator. Compiling reads only the nodes of the schemas it references,
      # so a schema that references itself compiles.
      def resolve(key)
        node = entry(key)
        node && [node, compile(node)]
      end

      # A node's validator, compiled once per node object for every handle of the instance. A datafile
      # that changes a schema holds a new node, so it compiles again, a view's nodes compile once since
      # they are the same object for the same mutations, and references resolve when a value is validated.
      def compile(node)
        return Engine::NOTHING unless node.is_a?(Hash)

        cached = @mutex.synchronize { current_caches && held(@compiled, @compiled_before, node) }
        return cached if cached

        validate = Engine.compile_node(node, self)
        @mutex.synchronize { current_caches && (@compiled[node] = validate) }
      end

      # A node's rules with the mutations an id names applied, made by the block once per node and id.
      def mutated(node, id)
        found = @mutex.synchronize { current_caches && held(@mutated, @mutated_before, node)&.[](id) }
        return found if found

        rules = yield
        @mutex.synchronize { current_caches && ((held(@mutated, @mutated_before, node) || (@mutated[node] = {}))[id] = rules) }
      end

      # Runs the block in a read of the schema, as a getter runs a flag's: modules'
      # before_evaluation sees { type: "schema", key:, context: }, and every condition reads
      # the context they leave. Conditions read through the SDK, so a segment means in a
      # schema what it means in a flag. The block gets the context and a matcher of
      # conditions and an input reader. Nothing is observed, for what answers nothing on its
      # own, such as a field's description.
      def read(schema, context)
        @api[:read].call({ type: "schema", key: schema, context: context || {} }) do |scope|
          yield scope.context, ->(conditions, reader) { scope.match_conditions(conditions, { input: reader }) }
        end
      end

      # Runs the block in the schema's evaluation, through every module phase, as read does
      # and then after_evaluation and observe_evaluation, so modules see the validation. The
      # block answers { reason:, details: }. A condition that fails, such as one reading a
      # dependency cycle, raises out of the walk and makes the answer "error", while an error
      # of the application's own that the block raises, such as a translator's, is raised
      # again once modules have seen the evaluation fail.
      def evaluate(schema, context)
        condition_failed = false
        thrown = nil
        evaluation = @api[:evaluate].call({ type: "schema", key: schema, context: context || {} }) do |scope|
          match = lambda do |conditions, reader|
            scope.match_conditions(conditions, { input: reader })
          rescue *Modules::CAUGHT
            condition_failed = true
            raise
          end
          begin
            yield scope.context, match
          rescue *Modules::CAUGHT => error
            thrown = error unless condition_failed
            raise
          end
        end
        raise thrown if thrown

        evaluation
      end

      # A number that changes when the instance's context or sticky values do, which a view's conditions
      # read. It listens from the first call on, so an instance without a view never makes the SDK work out what changed.
      def context_version
        # Registered under a mutex of its own, so no lock of the instance is taken while this one is held.
        @listen_mutex.synchronize do
          if @context_unlisten.nil? && !@closed
            bump = ->(_details) { @mutex.synchronize { @context_changes += 1 } }
            @context_unlisten = %w[context_set sticky_features_set sticky_variables_set].map { |event| @f.on(event, bump) }
          end
        end
        @mutex.synchronize { @context_changes }
      end

      # Whether this is the first report of the id in the current datafile. What was reported is
      # forgotten when the datafile's revision changes.
      def once?(id)
        revision = @api[:get_revision].call
        @mutex.synchronize do
          if revision != @reported_revision
            @reported_revision = revision
            @reported.clear
          end
          @reported.key?(id) ? false : (@reported[id] = true)
        end
      end

      def unsupported_pattern(pattern)
        return unless once?("pattern #{pattern}")

        @api[:report_diagnostic].call(level: "error", code: "schema_pattern_unsupported",
                                      message: "Pattern #{JSON.generate(pattern)} does not compile in Ruby, so it fails every value.",
                                      details: { pattern: pattern })
      end

      def mutation_failed(schema, error)
        return unless once?("mutation #{schema}")

        @api[:report_diagnostic].call(level: "error", code: "schema_mutation_error",
                                      message: "A mutation of schema #{JSON.generate(schema)} cannot be applied, so the rules it changes fail every value.",
                                      original_error: error, details: { schemaKey: schema })
      end

      def reference_too_deep(schema)
        return unless once?("depth #{schema}")

        @api[:report_diagnostic].call(level: "error", code: "schema_reference_depth",
                                      message: "Schema #{JSON.generate(schema)} fails the value closed, since the value is " \
                                               "nested more than #{Engine::MAX_REFERENCE_DEPTH} references deep.",
                                      details: { schemaKey: schema })
      end

      # A check in code, or an option source's lookup, that raised: its value fails closed, said once per check.
      def check_failed(schema, check, path, error)
        return unless once?("check #{JSON.generate([schema, check])}")

        @api[:report_diagnostic].call(level: "error", code: "schema_check_error",
                                      message: "Check #{JSON.generate(check)} of schema #{JSON.generate(schema)} threw or rejected, " \
                                               "so the value it checks fails closed.",
                                      original_error: error, details: { schemaKey: schema, check: check, path: path || "" })
      end

      # Reports schema_not_found once per key.
      def report_missing(key)
        return unless once?("missing #{key}")

        @api[:report_diagnostic].call(level: "warn", code: "schema_not_found",
                                      message: "Schema \"#{key}\" is not in the datafile. Check that a target delivers it.",
                                      details: { schemaKey: key })
      end

      # Two generations of each cache. A new datafile, or a full generation, makes the current maps the
      # previous ones and starts new ones, so a node a datafile keeps survives it and one unused for two
      # changes is dropped. Called with the mutex held.
      def current_caches
        rotate_caches if @compiled.size > CACHE_LIMIT || @mutated.size > CACHE_LIMIT
        true
      end

      def rotate_caches
        @compiled_before = @compiled
        @mutated_before = @mutated
        @compiled = {}.compare_by_identity
        @mutated = {}.compare_by_identity
      end

      # A node's entry in the current generation, or the previous one, whose hit moves into the current.
      def held(current, before, node)
        found = current[node]
        return found unless found.nil?

        found = before[node]
        current[node] = found unless found.nil?
        found
      end
      private :current_caches, :rotate_caches, :held

      Location = Struct.new(:node, :mpath, :scopes, :value, :required)
      Walk = Struct.new(:value, :start, :adjust)

      # Follows a path from a node, through references, properties, array items
      # and the values an open object allows. It stops at oneOf, and gives nil for
      # a path the schema does not describe. In a view, each node on the way, and
      # each schema it references, has its matching mutations applied for the value there.
      def self.locate(resolver, root, steps, mpath = [], scopes = [], walk = nil)
        node = root
        value = walk&.value
        required = false
        mpath = mpath.dup
        scopes = scopes.dup
        steps.each_with_index do |step, index|
          in_view = walk && index >= walk.start
          adjust = in_view ? walk.adjust : nil
          required = false
          # The node's messages, then those of each schema it references, at the same depth.
          seen = []
          resolved = adjust ? adjust.call(node, value) : node
          loop do
            return nil unless resolved.is_a?(Hash)

            scopes << Messages::Scope.new(resolved[:messages], mpath.length) if resolved[:messages].is_a?(Hash)
            key = resolved[:schema]
            break unless key.is_a?(String)
            return nil if seen.include?(key)

            seen << key
            target = resolver.node(key)
            resolved = adjust ? adjust.call(target, value) : target
          end
          return nil if resolved[:oneOf].is_a?(Array)

          case step.kind
          when :key
            properties = resolved[:properties]
            # A key required lists is required whatever properties holds.
            required = resolved[:required].is_a?(Array) && resolved[:required].include?(step.key)
            if properties.is_a?(Hash) && properties.key?(step.key.to_sym)
              node = properties[step.key.to_sym]
              mpath << step.key
            elsif resolved[:additionalProperties].is_a?(Hash)
              node = resolved[:additionalProperties]
              mpath << "*"
            else
              return nil
            end
            value = value.is_a?(Hash) ? value[step.key] : nil if in_view
          when :values
            return nil unless resolved[:additionalProperties].is_a?(Hash)

            node = resolved[:additionalProperties]
            mpath << "*"
            # * names no one value.
            value = nil if in_view
          else
            # An index or []: every item of an array is described alike.
            return nil unless resolved[:type] == "array"

            node = resolved.key?(:items) ? resolved[:items] : STRING_ITEMS
            mpath << "[]"
            value = step.kind == :index && value.is_a?(Array) ? value[step.index] : nil if in_view
          end
        end
        Location.new(node, mpath, scopes, value, required)
      end
    end
  end
end
