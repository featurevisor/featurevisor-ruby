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
      # What is remembered as reported, such as each schema key not found, before it starts again.
      MAX_REPORTED = 1024
      # The items of an array without items, which are strings, as one object, so its validator is kept.
      STRING_ITEMS = { type: "string" }.freeze
      # The value of an open object that allows any value, additionalProperties: true, which no rule judges.
      ANY_VALUE = {}.freeze

      attr_reader :f, :api

      def initialize(f)
        unless f.respond_to?(:add_module)
          raise ArgumentError, "Featurevisor::Schemas takes the instance create_featurevisor returns, not a child. " \
                               "Pass a child's context to validate instead."
        end

        @f = f
        @mutex = Mutex.new
        # What is kept by node, in two generations: each node's validator, its mutated rules by what matched,
        # and what the engine works out of it, such as its variants, by what the entry is.
        @kept = {}.compare_by_identity
        @kept_before = {}.compare_by_identity
        # What a schema's rules say of it, worked out once per datafile, by what it is and the schema's key, each
        # beside the entry it was worked out from, so it is never older than what it is asked about.
        @facts = {}
        # How many datafiles have been set, which what is reported is kept by, never the revision alone, since a
        # datafile set again with the same revision, as fixtures do, is another datafile.
        @sets = 0
        # The schema entries of the edition, and the SDK's count when they were last compared.
        @edition = 0
        @entries = []
        @revision = nil
        @seen = nil
        @editions = Mutex.new
        @unlisten = f.on("datafile_set", ->(_details) { @mutex.synchronize { @sets += 1; rotate_caches } })
        @reported = {}
        @reported_sets = nil
        # What each schema reads from outside its value, and the version each last made of it.
        @outside = {}
        @fingerprints = {}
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
        # Validations answer through every module phase, which a gem has when it has read.
        unless captured[:read]
          close
          raise ArgumentError, "featurevisor-schemas needs a featurevisor gem whose modules answer package evaluations, " \
                               "the release published with it or later"
        end
        @api = captured
      end

      def close
        @unlisten&.call
        @unlisten = nil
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
      alias node entry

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
        return Engine::NOTHING unless node.is_a?(Hash) && !node.equal?(ANY_VALUE)

        kept(node, :compiled) { Engine.compile_node(node, self) }
      end

      # A node's rules with the mutations an id names applied, made by the block, and the same object for the
      # same id while the node keeps it.
      def mutated(node, id)
        by_id = kept(node, :mutated) { {} }
        found = by_id[id]
        return found if found

        made = yield
        @mutex.synchronize do
          by_id.clear if by_id.size >= Engine::MAX_COMBINATIONS
          by_id[id] ||= made
        end
      end

      # What is kept for a node and a kind, made by the block when there is none. Two threads can make it
      # at once, and the first to store it wins, so every caller gets the same object.
      def kept(node, kind)
        # Read without the lock, as the SDK reads what it keeps: a hit costs a lookup, and a map being
        # replaced or filled by another thread is never half made.
        found = (@kept[node] || @kept_before[node])&.[](kind)
        return found unless found.nil? && block_given?

        made = yield
        @mutex.synchronize { current_caches && ((held(node) || (@kept[node] = {}))[kind] ||= made) }
      end

      # Keeps a value for a node and a kind, over any there was.
      def keep(node, kind, value)
        @mutex.synchronize { current_caches && ((held(node) || (@kept[node] = {}))[kind] = value) }
      end

      # A number that changes when any schema does, whatever revision the datafile gives, since what is kept of
      # one schema can rest on those it references. Nothing is compared while the SDK counts no change.
      def edition
        now = context_version
        return @edition if now == @seen

        @editions.synchronize do
          entries = @api[:get_entry_keys].call(SECTION).map { |key| entry(key) }
          revision = @api[:get_revision].call
          unless revision == @revision && entries.length == @entries.length && entries.zip(@entries).all? { |one, other| one.equal?(other) }
            @entries = entries
            @revision = revision
            @edition += 1
          end
          # Marked last, so another thread that finds it marked finds the new edition.
          @seen = now
          @edition
        end
      end

      # What a schema's rules say of it, worked out once per datafile and asked on every validation.
      def fact(name, key)
        by_key = (@facts[name] ||= {})
        # Read before the entry, so an older entry is never kept as the newer count's.
        now = context_version
        held = by_key[key]
        return held[2] if held && held[1] == now

        current = edition
        # A key the datafile lacks leaves nothing behind, since a request can name any key.
        node = entry(key)
        return false unless node

        found = held && held[3] == current && held[0].equal?(node) ? held[2] : yield(node)
        by_key[key] = [node, now, found, current].freeze
        found
      end

      # Whether a schema's keywords read values, at any node and through references, so its description follows the context.
      def reads_values?(key)
        fact(:values, key) { |node| Views.reads_values?(node, self) }
      end

      # Whether a schema can read a value otherwise than as given: an excluded field, a blank one or trimmed text.
      def reads_input?(key)
        fact(:input, key) { |node| Reading.reads_input?(node, self) }
      end

      # Whether a schema has mutations or variants, so its form data is read again under what it read.
      def reads_form_again?(key)
        fact(:form_again, key) do |node|
          Views.some_node(node, self, ->(each) { Engine.mutations?(each) || !Variants.variants_of(each, self).nil? })
        end
      end

      # Whether a schema has mutations whose conditions read the context alone, which a handle outside a view applies.
      def context_mutates?(key)
        fact(:context_mutates, key) do |node|
          Views.some_node(node, self, lambda do |each|
            each[:mutations].is_a?(Array) && each[:mutations].any? do |mutation|
              mutation.is_a?(Hash) && mutation[:conditions] != "*" && !Engine.reads_input?(mutation[:conditions])
            end
          end)
        end
      end

      # Whether a schema has issues entries at any depth, or a mutation that writes them, which a view's field judges on the whole input.
      def holds_entries?(key)
        fact(:entries, key) do |node|
          Views.some_node(node, self, lambda do |each|
            (each[:issues].is_a?(Array) && !each[:issues].empty?) ||
              (each[:mutations].is_a?(Array) && each[:mutations].any? do |mutation|
                mutation.is_a?(Hash) && mutation[:operations].is_a?(Array) &&
                  mutation[:operations].any? { |operation| operation.is_a?(Hash) && operation[:path].is_a?(Array) && operation[:path].include?("issues") }
              end)
          end)
        end
      end

      # Whether a schema has mutations that always apply, which a handle outside a view describes it with.
      def always_changes?(key)
        fact(:always, key) { |node| Views.always_changes?(node, self) }
      end

      # Whether a schema has no mutation, variant or read anywhere, so what describes one field describes every field like it.
      def plain?(key)
        fact(:plain, key) do |node|
          !Views.some_node(node, self, lambda do |each|
            Engine.mutations?(each) || !Variants.variants_of(each, self).nil? || Views.holds_reads?(each)
          end)
        end
      end

      # Whether what a schema says or accepts follows the context, through what its rules read.
      def follows_context?(key)
        fact(:context, key) { |node| Views.follows_context?(node, self) }
      end

      # What changes when the schema and the context do, for what renders with the schema: the schema's version,
      # and for a schema whose rules read the context, a digest of what they read answers, in a context merged over
      # the instance's, so a change to an attribute nothing reads changes nothing, and no context is held in clear.
      def contextual_version(key, context = nil)
        version = version(key)
        return version unless version.is_a?(String) && follows_context?(key)

        # Worked out again only once the context, a sticky value or the datafile has changed.
        stamp = "#{context_version} #{edition} #{Values.text_of(context)}"
        kept = @fingerprints[key]
        return kept[2] if kept && kept[0] == version && kept[1] == stamp

        node = entry(key)
        held = @outside[key]
        current = edition
        reads = held && held[1] == current && held[0].equal?(node) ? held[2] : Views.outside_reads_of(node, self).tap { |found| @outside[key] = [node, current, found] }
        absent = ->(answer) { answer.equal?(Values::ABSENT) ? "\u0000absent" : answer }
        answers = read(key, context) do |_context, match, source|
          answer = lambda do |work|
            absent.call(work.call)
          rescue StandardError
            "error"
          end
          reads.conditions.map { |conditions| answer.call(-> { match.call(conditions, ->(_path) { Values::ABSENT }) }) } +
            reads.sources.map { |each| answer.call(-> { source.call(each) }) }
        end
        made = "#{version} #{digest(Values.text_of(answers))}"
        @fingerprints.clear if @fingerprints.size >= MAX_REPORTED
        @fingerprints[key] = [version, stamp, made]
        made
      end

      # A short digest of text, FNV-1a in base 36, so a version holds what was read without showing it.
      def digest(text)
        hash = 0x811c9dc5
        text.each_codepoint do |code|
          # JavaScript's charCodeAt reads UTF-16 units, which a character beyond the BMP is two of.
          units = code > 0xFFFF ? [0xD800 + ((code - 0x10000) >> 10), 0xDC00 + ((code - 0x10000) & 0x3FF)] : [code]
          units.each { |unit| hash = ((hash ^ unit) * 0x01000193) & 0xFFFFFFFF }
        end
        hash.to_s(36)
      end

      # Each pattern compiles once, whichever nodes, views and mutations carry it.
      def pattern(source)
        Patterns.compile(source)
      end

      # Runs the block in a read of the schema, as a getter runs a flag's: modules'
      # before_evaluation sees { type: "schema", key:, context: }, and every condition reads
      # the context they leave. Conditions read through the SDK, so a segment means in a
      # schema what it means in a flag. The block gets the context and a matcher of
      # conditions and an input reader. Nothing is observed, for what answers nothing on its
      # own, such as a field's description.
      def read(schema, context)
        @api[:read].call({ type: "schema", key: schema, context: context || {} }) do |scope|
          yield -> { scope.context }, ->(conditions, reader) { scope.match_conditions(conditions, { input: reader }) }, ->(source) { scope.read(source) }
        end
      end

      # Runs the block in the schema's evaluation, through every module phase, as read does
      # and then after_evaluation and observe_evaluation, so modules see the validation. The
      # block gets a function that reads the context, and answers { reason:, details: }. A condition that fails, such as one reading a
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
          read = lambda do |source|
            scope.read(source)
          rescue *Modules::CAUGHT
            condition_failed = true
            raise
          end
          begin
            yield -> { scope.context }, match, read
          rescue *Modules::CAUGHT => error
            thrown = error unless condition_failed
            raise
          end
        end
        raise thrown if thrown

        evaluation
      end

      # A number that changes whenever what evaluations read can have: the context, sticky values, the datafile
      # or the modules. The SDK counts a change before any listener hears of it.
      def context_version
        @api[:get_generation].call
      end

      # Whether this is the first report of the id in the current datafile. What was reported is
      # forgotten when a datafile is set.
      def once?(id)
        @mutex.synchronize do
          # Keys a request names can be anything, so what is remembered is bounded, and told again past it.
          if @sets != @reported_sets || @reported.size >= MAX_REPORTED
            @reported_sets = @sets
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
                                      message: "Schema #{JSON.generate(schema)} fails the value closed, since " \
                                               "its references nest more than #{Engine::MAX_REFERENCE_DEPTH} deep in the value, or come back to it at the same value.",
                                      details: { schemaKey: schema })
      end

      def stack_too_deep(schema, error)
        return unless once?("stack #{schema}")

        @api[:report_diagnostic].call(level: "error", code: "schema_reference_depth",
                                      message: "Schema #{JSON.generate(schema)} fails the value closed, since it nests deeper " \
                                               "than the stack of this thread or fiber holds.",
                                      original_error: error, details: { schemaKey: schema })
      end

      # A keyword or a format from a newer release, which fails the values it applies to closed, said once.
      def unsupported_keyword(schema, keyword, format = nil, construct = nil)
        return unless once?(JSON.generate(["keyword", schema, keyword, format, construct]))

        what = format.nil? ? "keyword #{JSON.generate(keyword)}" : "format #{JSON.generate(format)}"
        details = { schemaKey: schema, keyword: keyword }
        details[:format] = format unless format.nil?
        details[:construct] = construct unless construct.nil?
        message = if construct.nil?
                    "Schema #{JSON.generate(schema)} uses #{what}, which this release of featurevisor-schemas does not read, " \
                      "so the values it applies to fail closed. Upgrade the gem, or keep the keyword out of what this application's target delivers."
                  else
                    "Schema #{JSON.generate(schema)} has conditions with #{construct}, which this release of the SDK does not read, so the values " \
                      "they apply to fail closed rather than pass a rule that would refuse them. Upgrade the SDK, or keep the conditions out of what this application's target delivers."
                  end
        @api[:report_diagnostic].call(level: "error", code: "schema_keyword_unsupported", message: message, details: details)
      end

      # The first construct in conditions the SDK does not know, where the SDK can say, or nil.
      def unsupported_condition(conditions)
        find = @api[:find_unsupported_condition]
        find ? find.call(conditions, { readers: { input: ->(_path) {} } }) : nil
      end

      # A limit or a list a schema reads that has no value, or one it cannot use, said once.
      def fail_read(schema, problem)
        return unless once?(JSON.generate([problem.code, schema, problem.keyword, problem.read]))

        why = problem.code == "schema_read_missing" ? "which has no value, so the values it applies to fail closed. Give it one, or say what the keyword does without it with ifMissing." : "whose value it cannot use, so the values it applies to fail closed."
        @api[:report_diagnostic].call(level: "error", code: problem.code,
                                      message: "Keyword #{problem.keyword} of schema #{JSON.generate(schema)} reads #{problem.read}, #{why}",
                                      details: { schemaKey: schema, keyword: problem.keyword, read: problem.read })
      end

      # A validation that runs without a limit says so every time, for telemetry that counts them.
      def read_skipped(schema, skipped)
        keyword, read = skipped
        @api[:report_diagnostic].call(level: "debug", code: "schema_read_skipped",
                                      message: "Schema #{JSON.generate(schema)} validated without #{keyword}, since #{read} has no value.",
                                      details: { schemaKey: schema, keyword: keyword, read: read })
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

      # Two generations of what is kept. A new datafile, or a full generation, makes the current map the
      # previous one and starts a new one, so a node a datafile keeps survives it and one unused for two
      # changes is dropped. Called with the mutex held.
      def current_caches
        rotate_caches if @kept.size > CACHE_LIMIT
        true
      end

      def rotate_caches
        @kept_before = @kept
        @kept = {}.compare_by_identity
        @facts = {}
      end

      # A node's entry in the current generation, or the previous one, whose hit moves into the current.
      def held(node)
        found = @kept[node]
        return found unless found.nil?

        found = @kept_before[node]
        @kept[node] = found unless found.nil?
        found
      end
      private :current_caches, :rotate_caches, :held

      # Where a field is: its node, the message path and messages around it, its value in a view, whether the
      # object it sits in requires it and the key beside it that brings it along through dependentRequired, the
      # object around it, whether it or one it sits in is excluded, and whether the path names no one value.
      Location = Struct.new(:node, :mpath, :scopes, :value, :required, :dependent_on, :around, :excluded, :open, :read_only)
      # How a view walks: its values, from which step they apply, what applies a node's matching mutations,
      # and whether it has no values and only applies the mutations that always do.
      Walk = Struct.new(:value, :start, :adjust, :open)

      # Whether an object allows values for keys it does not list: a schema for them, or any value, unless it is a
      # variant no value has chosen.
      def self.open_values?(node)
        additional = node[:additionalProperties]
        additional.is_a?(Hash) || (additional == true && !Variants.unchosen?(node))
      end

      # Whether an object lists a field.
      def self.field?(node, key)
        node[:properties].is_a?(Hash) && node[:properties].key?(key.to_sym)
      end

      # Follows a path from a node, through references, properties, array items, a nullable object and the
      # branches one field tells apart, and the values an open object allows. It stops at any other oneOf, and
      # gives nil for a path the schema does not describe. In a view, each node on the way, and each schema it
      # references, has its matching mutations applied for the value there.
      # With a block, it is called with each step's index and the node the path has reached there.
      def self.locate(resolver, root, steps, start = nil, walk = nil)
        node = root
        value = walk ? walk.value : Values::ABSENT
        required = false
        dependent_on = nil
        around = nil
        excluded = false
        # Whether an object the field sits in is read only, which makes the field read only too.
        read_only = false
        open = walk.nil? || walk.open
        mpath = (start ? start.mpath : []).dup
        scopes = (start ? start.scopes : []).dup
        # The schemas referenced and the nodes passed at one step, emptied and used again at the next.
        seen = []
        passed = []
        steps.each_with_index do |step, index|
          in_view = walk && index >= walk.start
          adjust = in_view ? walk.adjust : nil
          required = false
          dependent_on = nil
          # The node's messages, then those of each schema it references, at the same depth.
          seen.clear
          # A nullable branch can lead back to the node it is in, which no path goes through.
          passed.clear
          resolved = adjust ? adjust.call(node, value) : node
          loop do
            # Variants of variants are new objects each time, so the count stops them too.
            return nil if !resolved.is_a?(Hash) || passed.length > Engine::MAX_REFERENCE_DEPTH || passed.any? { |each| each.equal?(resolved) }

            passed << resolved
            scopes << Messages::Scope.new(resolved[:messages], mpath.length) if resolved[:messages].is_a?(Hash)
            key = resolved[:schema]
            variant = key.is_a?(String) ? nil : Variants.variant_for(resolved, value, resolver)
            if variant && step.kind == :key && !field?(variant, step.key)
              other = Variants.variant_with(resolved, step.key, resolver)
              # In a view, a field of a variant the value does not say it is does not apply.
              if other && field?(other, step.key)
                variant = other
                excluded ||= in_view && !open ? true : false
              end
            end
            # An object that can be null has the fields of its other branch.
            inner = variant || (key.is_a?(String) ? nil : Derived.nullable_of(resolved, resolver))
            if inner
              resolved = adjust ? adjust.call(inner, value) : inner
              next
            end
            return nil if resolved[:oneOf].is_a?(Array)
            break unless key.is_a?(String)
            return nil if seen.include?(key)

            seen << key
            target = Engine.reference_of(resolved, resolver)
            resolved = adjust ? adjust.call(target, value) : target
          end

          # An object that is read only makes every field inside it read only, as excluded reaches them.
          read_only ||= Engine.annotations_of(node, resolver)&.[](:readOnly) == true ||
                        (resolved[:annotations].is_a?(Hash) && resolved[:annotations][:readOnly] == true)
          case step.kind
          when :key
            fields = Engine.named_fields(resolved[:properties], resolver)
            # A key required lists is required whatever properties holds.
            required = resolved[:required].is_a?(Array) && resolved[:required].include?(step.key)
            if !required && resolved[:dependentRequired].is_a?(Hash)
              keys = Engine.required_keys(resolved, value)
              required = keys.key?(step.key)
              dependent_on = keys[step.key]
            end
            if fields.key?(step.key)
              node = fields[step.key]
              # A view that starts at a field has no input for what is around it, so only what is inside it can say the
              # field does not apply, and it is judged rather than let through.
              excluded ||= node.is_a?(Hash) && node[:excluded] == true && (!walk || index >= walk.start)
              mpath << step.key
            elsif open_values?(resolved)
              # An open object that allows any value has a value no rule judges.
              node = resolved[:additionalProperties].is_a?(Hash) ? resolved[:additionalProperties] : ANY_VALUE
              mpath << "*"
            else
              return nil
            end
            if in_view
              around = value
              value = Values.child_of(value, step.key)
            end
          when :values
            return nil unless open_values?(resolved)

            node = resolved[:additionalProperties].is_a?(Hash) ? resolved[:additionalProperties] : ANY_VALUE
            mpath << "*"
            # * names no one value.
            open = true
            if in_view
              around = value
              value = Values::ABSENT
            end
          else
            # An index or []: every item of an array is described alike.
            return nil unless resolved[:type] == "array"

            node = resolved.key?(:items) ? resolved[:items] : STRING_ITEMS
            mpath << "[]"
            open ||= step.kind == :items
            value = step.kind == :index && value.is_a?(Array) ? value.fetch(step.index, Values::ABSENT) : Values::ABSENT if in_view
          end
          yield index, node if block_given?
        end
        Location.new(node, mpath, scopes, value, required, dependent_on, around, excluded, open, read_only)
      end

      # A path's steps with * for each key an open object does not list, as the paths of what rules read name
      # one. A path the schema does not describe is as it was.
      def self.with_open_keys(steps, root, resolver)
        found = locate(resolver, root, steps)
        return steps unless found&.mpath&.include?("*")

        steps.zip(found.mpath).map { |step, at| at == "*" && step.kind == :key && step.key != "*" ? Paths::VALUES : step }
      end
    end
  end
end
