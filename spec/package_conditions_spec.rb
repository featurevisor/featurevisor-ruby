# frozen_string_literal: true

require "json"
require "featurevisor"

# A package's conditions, such as a schema's, answered by the instance's one engine:
# readers for the leaves only the package knows, reads of either side through
# valueFrom, and constructs this SDK does not know failing the whole block closed.
RSpec.describe "a package's conditions" do
  def unknown_operator
    { attribute: "country", operator: "equalsIgnoringCase", value: "NL" }
  end

  def dutch
    { attribute: "country", operator: "equals", value: "nl" }
  end

  def codes(diagnostics)
    diagnostics.map { |diagnostic| diagnostic[:code] }
  end

  let(:supported) { Featurevisor.const_get(:Supported) }

  def setup_api(datafile = nil)
    diagnostics = []
    f = Featurevisor.create_featurevisor(
      datafile: datafile || { schemaVersion: "4", revision: "1", featurevisorVersion: "4.99.0",
                              segments: { dutch: { conditions: [{ attribute: "country", operator: "equals", value: "nl" }] } },
                              features: {} },
      context: { country: "nl" }, log_level: "warn",
      on_diagnostic: ->(diagnostic) { diagnostics << diagnostic }
    )
    api = nil
    f.add_module(name: "@featurevisor/schemas", setup: ->(module_api) { api = module_api })
    [f, api, diagnostics]
  end

  def checks(f)
    f.instance_variable_get(:@datafile).package_checks
  end

  def object_checks(f)
    f.instance_variable_get(:@datafile).package_object_checks
  end

  it "reports once per entry and set of readers, with the package as the entity" do
    f, api, diagnostics = setup_api
    text = JSON.generate({ not: [unknown_operator] })
    3.times { expect(api[:match_conditions].call(text, {}, { type: "schema", key: "signUp" })).to be(false) }
    expect(diagnostics).to eq([{
      level: "warn", code: "condition_unsupported",
      message: "Conditions with operator equalsIgnoringCase are newer than this SDK, so they do not match",
      details: { entityType: "schema", entityKey: "signUp", construct: "operator equalsIgnoringCase",
                 featurevisorVersion: "4.99.0" }
    }])
    # Each entry reports its own, so two entries with the same conditions both say so.
    expect(api[:match_conditions].call(text, {}, { type: "schema", key: "register" })).to be(false)
    expect(diagnostics.map { |item| item[:details][:entityKey] }).to eq(%w[signUp register])
    # Without a key the detail is left out rather than null, and the module's name is the type.
    expect(api[:match_conditions].call(text, {})).to be(false)
    expect(diagnostics.last[:details]).to eq(entityType: "@featurevisor/schemas", construct: "operator equalsIgnoringCase",
                                              featurevisorVersion: "4.99.0")
    # A new datafile may check and report again.
    f.set_datafile(f.instance_variable_get(:@datafile).get_datafile.merge(revision: "2"))
    expect(api[:match_conditions].call(text, {}, { type: "schema", key: "signUp" })).to be(false)
    expect(diagnostics.length).to eq(4)
  end

  it "checks per set of readers, whatever their order" do
    _f, api, diagnostics = setup_api
    leaf = JSON.generate({ input: "a", operator: "exists" })
    read = ->(path) { path == "a" ? 1 : Featurevisor::Conditions.missing_value }
    options = { type: "schema", key: "signUp" }
    # Without the reader its leaf is unknown, with it the same text is known.
    expect(api[:match_conditions].call(leaf, {}, options)).to be(false)
    expect(api[:match_conditions].call(leaf, {}, options.merge(readers: { input: read }))).to be(true)
    expect(api[:match_conditions].call(leaf, {}, options.merge(readers: { "input" => read, "other" => read }))).to be(true)
    expect(api[:match_conditions].call(leaf, {}, options.merge(readers: { other: read, input: read }))).to be(true)
    expect(codes(diagnostics)).to eq(["condition_unsupported"])
  end

  it "checks text and objects once, and reports once" do
    f, api, diagnostics = setup_api
    allow(supported).to receive(:find_unsupported_condition).and_call_original
    text = JSON.generate(dutch)
    known = dutch.dup
    unknown = unknown_operator.dup
    3.times do
      expect(api[:match_conditions].call(text, {})).to be(true)
      expect(api[:match_conditions].call(known, {})).to be(true)
      expect(api[:match_conditions].call(unknown, {})).to be(false)
    end
    # Once each, and the unknown construct a second time as the copy its keys might need.
    expect(supported).to have_received(:find_unsupported_condition).exactly(4).times
    # An object made for each call is a new object, checked again.
    2.times { expect(api[:match_conditions].call(dutch.dup, {})).to be(true) }
    expect(supported).to have_received(:find_unsupported_condition).exactly(6).times
    # Each check is kept by its object's identity, and with symbol keys matches the object itself.
    expect(object_checks(f).keys.count { |kept| kept.equal?(known) }).to eq(1)
    expect(object_checks(f)[known].first).to equal(known)
    expect(object_checks(f)[known.dup]).to be_nil
    # A new datafile lets go of them, and checks again.
    f.set_datafile(f.instance_variable_get(:@datafile).get_datafile.merge(revision: "2"))
    expect(checks(f)).to be_empty
    expect(object_checks(f)).to be_empty
    expect(api[:match_conditions].call(known, {})).to be(true)
    expect(supported).to have_received(:find_unsupported_condition).exactly(7).times
    expect(codes(diagnostics)).to eq(["condition_unsupported"])
  end

  it "reads conditions given with text keys as the package holds them on each call" do
    f, api, diagnostics = setup_api
    checked = 0
    allow(supported).to receive(:find_unsupported_condition).and_wrap_original do |original, *arguments|
      checked += 1
      original.call(*arguments)
    end
    conditions = { "or" => [{ "attribute" => "country", "operator" => "equals", "value" => "de" }, "dutch"] }
    2.times { expect(api[:match_conditions].call(conditions, {})).to be(true) }
    expect(api[:match_conditions].call({ "attribute" => "country", "operator" => "equalsIgnoringCase", "value" => "NL" }, {}))
      .to be(false)
    expect(codes(diagnostics)).to eq(["condition_unsupported"])
    # The entry keeps the check, and the object only so no other takes its identity.
    expect(object_checks(f)[conditions].first).to equal(conditions)
    before = checked

    # A change the package makes after the first match is read on the next call, a
    # member of a group and a leaf's value alike, and is not checked again.
    conditions["or"][1] = "nobody"
    expect(api[:match_conditions].call(conditions, {})).to be(false)
    conditions["or"][0]["value"] = "nl"
    expect(api[:match_conditions].call(conditions, {})).to be(true)
    expect(api[:match_conditions].call(conditions, {}, { readers: { input: ->(_path) { 1 } } })).to be(true)
    conditions["or"][0]["operator"] = "notEquals"
    expect(api[:match_conditions].call(conditions, {})).to be(false)
    # Only the new set of readers checked them again, a group and its members.
    expect(checked - before).to eq(2)
    # Within a package evaluation too.
    api[:evaluate].call({ type: "schema", key: "signUp" }) do |scope|
      expect(scope.match_conditions(conditions)).to be(false)
      conditions["or"][0]["operator"] = "equals"
      expect(scope.match_conditions(conditions)).to be(true)
    end

    # Readers and valueFrom read either side with text keys too.
    value = { "total" => 10, "limit" => 12 }
    readers = { readers: { "input" => ->(path) { value.key?(path) ? value[path] : Featurevisor::Conditions.missing_value } } }
    below = { "input" => "total", "operator" => "lessThan", "valueFrom" => { "input" => "limit" } }
    against = { "attribute" => "cart", "operator" => "lessThan", "valueFrom" => { "input" => "limit" } }
    2.times do
      expect(api[:match_conditions].call(below, {}, readers)).to be(true)
      expect(api[:match_conditions].call(against, { cart: 11 }, readers)).to be(true)
      expect(api[:match_conditions].call(against, { cart: 13 }, readers)).to be(false)
      # A missing left side matches nothing, so notEquals does not match either.
      expect(api[:match_conditions].call(against.merge("operator" => "notEquals"), {}, readers)).to be(false)
    end
    expect(codes(diagnostics)).to eq(["condition_unsupported"])
  end

  it "has each set of readers find and report its own construct" do
    _f, api, diagnostics = setup_api
    read = ->(_path) { 1 }
    # Known with an input reader, but its valueFrom names a source only another reader answers.
    leaf = { input: "a", operator: "equals", valueFrom: { session: "b" } }
    options = { type: "schema", key: "signUp" }
    expect(api[:match_conditions].call(leaf, {}, options.merge(readers: { input: read }))).to be(false)
    expect(api[:match_conditions].call(leaf, {}, options.merge(readers: { input: read, session: read }))).to be(true)
    # A second set without input finds its own construct, the comparison itself.
    expect(api[:match_conditions].call(leaf, {}, options.merge(readers: { session: read }))).to be(false)
    2.times { expect(api[:match_conditions].call(leaf, {}, options.merge(readers: { session: read }))).to be(false) }
    expect(diagnostics.map { |item| item[:details][:construct] }).to eq(["valueFrom session", "comparison input,operator,valueFrom"])
  end

  it "starts each memory over at its bound, so a new construct always reports and a repeated one once per cycle" do
    f, api, diagnostics = setup_api
    stub_const("Featurevisor::PackageConditions::CHECKS_LIMIT", 3)
    stub_const("Featurevisor::PackageConditions::PARSES_LIMIT", 3)
    stub_const("Featurevisor::PackageConditions::REPORTS_LIMIT", 2)
    datafile = f.instance_variable_get(:@datafile)
    reports = datafile.instance_variable_get(:@package_reports)
    options = { type: "schema", key: "signUp" }
    match = lambda do |conditions|
      expect(api[:match_conditions].call(conditions, {}, options)).to be(false)
      # No memory ever holds more than its bound.
      expect([checks(f).size, object_checks(f).size, datafile.package_conditions.size, reports.size])
        .to satisfy { |sizes| sizes[0] <= 3 && sizes[1] <= 3 && sizes[2] <= 3 && sizes[3] <= 2 }
    end
    constructs = -> { diagnostics.map { |diagnostic| diagnostic[:details][:construct] } }

    # One construct in many conditions, as text and as objects, reports once, as its
    # report is the only one and never starts over.
    texts = 6.times.map { |index| JSON.generate([unknown_operator.merge(value: index.to_s)]) }
    objects = 6.times.map { |index| [unknown_operator.merge(value: index.to_s)] }
    2.times { (texts + objects).each { |conditions| match.call(conditions) } }
    expect(checks(f).size).to be_positive
    expect(object_checks(f).keys).to all(satisfy { |kept| objects.any? { |conditions| conditions.equal?(kept) } })
    expect(constructs.call).to eq(["operator equalsIgnoringCase"])

    # A construct not seen before always reports, though the reports start over.
    future = 5.times.map { |index| [{ attribute: "country", operator: "future#{index}", value: "nl" }] }
    future.each { |conditions| match.call(conditions) }
    expect(constructs.call.drop(1)).to eq(5.times.map { |index| "operator future#{index}" })
    # One still remembered does not report again. One the reports have let go of
    # reports once more, then not again until they start over.
    diagnostics.clear
    3.times { match.call(future[4]) }
    expect(diagnostics).to eq([])
    4.times { match.call(future[0]) }
    expect(constructs.call).to eq(["operator future0"])
    # Calls past the bound never report on every call.
    20.times { |index| match.call(future[index % 2]) }
    expect(constructs.call.length).to be <= 3
  end

  it "fails the whole block when a segment in it fails closed" do
    _f, api, = setup_api({ schemaVersion: "4", revision: "1", segments: {
      future: { conditions: [unknown_operator] }, dutch: { conditions: [dutch] }
    }, features: {} })
    # Reached, as an or whose earlier branch matched never reaches it.
    [{ not: ["future"] }, { or: ["future", "dutch"] }, ["dutch", { not: [{ not: ["future"] }] }]].each do |conditions|
      expect(api[:match_conditions].call(conditions, {})).to be(false), conditions.inspect
      expect(api[:evaluate].call({ type: "schema", key: "s" }) { |scope| scope.match_conditions(conditions) }).to be(false)
    end
    expect(api[:match_conditions].call({ not: ["dutch"] }, { country: "de" })).to be(true)
    expect(api[:match_conditions].call({ or: ["dutch", "future"] }, {})).to be(true)
  end

  it "compares a leaf with nothing as JavaScript compares with undefined" do
    _f, api, = setup_api
    value = { "tags" => ["a"], "nothing" => nil }
    readers = { readers: { input: ->(path) { value.key?(path) ? value[path] : Featurevisor::Conditions.missing_value } } }
    match = api[:match_conditions]
    expect(match.call({ input: "tags", operator: "includes" }, {}, readers)).to be(false)
    expect(match.call({ input: "tags", operator: "notIncludes" }, {}, readers)).to be(false)
    expect(match.call({ input: "tags", operator: "notIncludes", value: nil }, {}, readers)).to be(true)
    expect(match.call({ input: "missing", operator: "equals" }, {}, readers)).to be(true)
    expect(match.call({ input: "nothing", operator: "equals" }, {}, readers)).to be(false)
  end

  it "reads each call through its own readers when one scope is matched from several threads" do
    _f, api, = setup_api
    # Each leaf reads through the call's own readers, which pass so other threads run
    # between them, and each thread's own literal says whose readers a leaf read.
    shared = [
      { input: "first", operator: "equals", valueFrom: { input: "expected" } },
      { attribute: "country", operator: "notEquals", valueFrom: { input: "second" } }
    ]
    wrong = Queue.new
    api[:evaluate].call({ type: "schema", key: "s" }) do |scope|
      8.times.map do |index|
        Thread.new do
          readers = { input: ->(_path) { Thread.pass; index } }
          own = shared + %w[a b c].map { |path| { input: path, operator: "equals", value: index } }
          25.times { wrong << index unless scope.match_conditions(own, readers) }
        end
      end.each(&:join)
    end
    expect(wrong.size).to eq(0)
  end

  it "keeps its readers from the evaluations of the features it reads" do
    seen = []
    f, api, = setup_api({ schemaVersion: "4", revision: "1", segments: {}, features: {
      paid: { bucketBy: "userId", traffic: [{ key: "all", conditions: "*", percentage: 100_000 }] }
    } })
    f.add_module(name: "observer", before_evaluation: lambda { |options|
      seen << options.keys.any? { |name| name.to_s.include?("readers") }
      options
    })
    readers = { readers: { input: ->(_path) { 1 } } }
    expect(api[:match_conditions].call([{ feature: "paid" }, { input: "a", operator: "equals", value: 1 }], {}, readers)).to be(true)
    expect(seen).to eq([false])
  end

  it "reads on either side of a package's reader" do
    source = {
      schemaVersion: "4", revision: "1", segments: {},
      features: {
        # Off for everyone, and its variable has no disabledValue, so it has no value.
        off: { bucketBy: "userId", variablesSchema: { limit: { type: "integer", defaultValue: 10 } },
               traffic: [{ key: "nobody", conditions: "*", percentage: 0 }] },
        shipping: { bucketBy: "userId", variablesSchema: { threshold: { type: "integer", defaultValue: 5000 } },
                    traffic: [{ key: "all", conditions: "*", percentage: 100_000 }] }
      },
      variables: {
        limit: { type: "integer", defaultValue: 4000 },
        # Its conditions never match and it has no disabledValue, so it has no value.
        unset: { type: "integer", defaultValue: 1, conditions: [{ attribute: "never", operator: "exists" }] }
      }
    }
    reads = []
    diagnostics = []
    f = Featurevisor.create_featurevisor(datafile: source, log_level: "warn",
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
    f.add_module(name: "count", before_evaluation: lambda { |options|
      reads << [options[:type], options[:feature_key], options[:variable_key], options[:dependency_of]]
      options
    })
    api = nil
    f.add_module(name: "@featurevisor/schemas", setup: ->(module_api) { api = module_api })
    value = { "guests" => 5000, "total" => 10 }
    readers = { "input" => ->(path) { value.key?(path) ? value[path] : Featurevisor::Conditions.missing_value } }
    match = lambda do |conditions, context = {}|
      api[:evaluate].call({ type: "schema", key: "booking", context: context }) { |scope| scope.match_conditions(conditions, readers) }
    end
    expect(match.call({ input: "guests", operator: "greaterThan", valueFrom: { variable: "limit" } })).to be(true)
    expect(reads).to include(["variable", nil, "limit", { type: "schema", key: "booking" }])
    expect(match.call({ input: "guests", operator: "lessThanOrEquals", valueFrom: { feature: "shipping", variable: "threshold" } }))
      .to be(true)
    expect(match.call({ attribute: "cartTotal", operator: "greaterThan", valueFrom: { input: "total" } }, { cartTotal: 11 })).to be(true)
    expect(match.call({ attribute: "cartTotal", operator: "greaterThan", valueFrom: { input: "total" } })).to be(false)
    # A variable with no value on the left matches nothing.
    expect(match.call({ feature: "off", variable: "limit", operator: "notEquals", valueFrom: { input: "total" } })).to be(false)
    # The safe rule for a missing side, which two reads of the package do not follow.
    expect(match.call({ input: "total", operator: "notEquals", valueFrom: { variable: "unset" } })).to be(true)
    expect(match.call({ input: "missing", operator: "notEquals", valueFrom: { variable: "limit" } })).to be(false)
    expect(match.call({ input: "missing", operator: "equals", valueFrom: { input: "absent" } })).to be(true)
    expect(diagnostics).to eq([])
  end

  # Hashes with text keys are matched as they are, by an engine of their own. It must
  # answer as the engine answers the same conditions with symbol keys, which is what
  # converting them on each call gave.
  describe "hashes with text keys" do
    def text_keys(value)
      case value
      when Hash then value.to_h { |key, item| [key.is_a?(Symbol) ? key.name : key, text_keys(item)] }
      when Array then value.map { |item| text_keys(item) }
      else value
      end
    end

    def parity_datafile
      {
        schemaVersion: "4", revision: "1", featurevisorVersion: "4.99.0",
        segments: {
          dutch: { conditions: [{ attribute: "country", operator: "equals", value: "nl" }] },
          future: { conditions: [{ attribute: "country", operator: "equalsIgnoringCase", value: "NL" }] },
          paying: { conditions: [{ variable: "limit", operator: "greaterThan", value: 10 }] }
        },
        features: {
          paid: { bucketBy: "userId", variablesSchema: { settings: { type: "object", defaultValue: { a: 1, list: [1, 2] } } },
                  variations: [{ value: "on", weight: 100 }],
                  traffic: [{ key: "all", conditions: "*", percentage: 100_000, allocation: [{ variation: "on", range: [0, 100_000] }] }] },
          off: { bucketBy: "userId", variablesSchema: { limit: { type: "integer", defaultValue: 10 } },
                 traffic: [{ key: "nobody", conditions: "*", percentage: 0 }] }
        },
        variables: {
          limit: { type: "integer", defaultValue: 40 },
          unset: { type: "integer", defaultValue: 1, conditions: [{ attribute: "never", operator: "exists" }] }
        }
      }
    end

    def parity_context
      { country: "nl", age: 30, tags: %w[a nl], version: "1.2.3", joined: "2024-01-01T00:00:00Z", blank: "", nothing: nil,
        userId: "user-1" }
    end

    def parity_readers
      input = { "a" => "nl", "b" => 30, "c" => %w[a nl], "d" => nil, "e" => "1.2.0" }
      read = ->(path) { input.key?(path) ? input[path] : Featurevisor::Conditions.missing_value }
      { input: read, other: ->(path) { path == "x" ? 30 : Featurevisor::Conditions.missing_value } }
    end

    # Every kind of leaf and group, those the unknown check refuses included, since the
    # engines must agree on anything they are given.
    def parity_shapes
      operators = Featurevisor.const_get(:Supported)::OPERATORS.keys + ["equalsIgnoringCase", 5, nil]
      values = ["nl", 30, 30.0, %w[a nl], "1.2.0", "2025-01-01T00:00:00Z", nil, "^N", "", { a: 1 }, true]
      sides = [{ attribute: "country" }, { attribute: "age" }, { attribute: "tags" }, { attribute: "version" },
               { attribute: "joined" }, { attribute: "blank" }, { attribute: "nothing" }, { attribute: "absent" },
               { attribute: 5 }, { input: "a" }, { input: "b" }, { input: "c" }, { input: "d" }, { input: "e" },
               { input: "absent" }, { other: "x" }, { variable: "limit" }, { variable: "unset" },
               { feature: "paid", variable: "settings", path: ["list", 1] }, { feature: "off", variable: "limit" }]
      froms = [{ attribute: "age" }, { attribute: "absent" }, { attribute: 5 }, { input: "a" }, { input: "b" }, { input: "absent" },
               { other: "x" }, { variable: "limit" }, { variable: "unset" }, { variable: "limit", path: [] },
               { feature: "paid", variable: "settings", path: ["a"] }, { feature: "off", variable: "limit" }, {}, "age"]
      leaves = sides.product(operators, values).map { |side, operator, value| side.merge(operator: operator, value: value) }
      leaves += sides.product(%w[equals notEquals lessThan in notIn includes notIncludes matches exists], froms)
                     .map { |side, operator, from| side.merge(operator: operator, valueFrom: from) }
      leaves += sides.map { |side| side.merge(operator: "equals") }
      leaves += sides.map { |side| side.merge(operator: "matches", value: "^N", regexFlags: "i") }
      leaves += sides.map { |side| side.merge(operator: "equals", value: "nl", extra: 1) }
      leaves += sides.map { |side| side.merge(value: "nl") }
      leaves += [{ feature: "paid" }, { feature: "paid", enabled: false }, { feature: "paid", variation: "on" },
                 { feature: "off", enabled: true }, { feature: "paid", variation: "off", extra: 1 }, {}, { something: 1 }]
      groups = [
        { and: [leaves[0], "dutch"] }, { or: [leaves[1], leaves[2]] }, { not: [leaves[0]] }, { and: [] }, { or: [] },
        { not: [] }, { or: "dutch" }, { and: [leaves[0]], or: [leaves[1]] }, { not: [{ or: ["future", leaves[0]] }] },
        { and: [{ not: ["paying"] }, { input: "a", operator: "equals", valueFrom: { attribute: "country" } }] }
      ]
      leaves + groups + ["dutch", "future", "paying", "*", "missing", [], [leaves[0], "dutch"], [{ and: ["dutch"] }], 5, nil]
    end

    it "answers as the conditions with symbol keys do, unknown constructs included" do
      f = Featurevisor.create_featurevisor(datafile: parity_datafile, context: parity_context, log_level: "fatal")
      unified = Featurevisor::UnifiedConditions
      # The engines alone, without the unknown check, as a package's call runs them.
      engine = lambda do |conditions, readers, text|
        dependencies = f.send(:get_evaluation_dependencies, {})
        session = dependencies[:__featurevisor_session] ||= Featurevisor::EvaluationSession.new
        session.run({ type: "schema", __featurevisor_entry_key: "parity" }) do
          options = readers.empty? ? dependencies : dependencies.merge(__featurevisor_readers: readers)
          text ? unified.send(:text_matches?, conditions, options) : unified.matches?(conditions, options)
        end
      rescue StandardError => error
        error.class
      end
      shapes = parity_shapes
      expect(shapes.length).to be > 9000
      answers = Hash.new(0)
      [parity_readers, {}].each do |readers|
        shapes.each do |shape|
          expected = engine.call(shape, readers, false)
          answers[expected] += 1
          expect(engine.call(text_keys(shape), readers, true)).to eq(expected), "#{shape.inspect} with #{readers.keys}"
          # Within a group and a list too.
          expect(engine.call(text_keys({ or: [shape] }), readers, true)).to eq(engine.call({ or: [shape] }, readers, false))
          expect(engine.call(text_keys([shape, "*"]), readers, true)).to eq(engine.call([shape, "*"], readers, false))
        end
      end
      # Both answers are well represented, so agreeing is not agreeing on false alone.
      expect(answers[true]).to be > 1000
      expect(answers[false]).to be > 1000
    end

    it "answers and reports through a package as the conditions with symbol keys do" do
      run = lambda do |form|
        diagnostics = []
        f = Featurevisor.create_featurevisor(datafile: parity_datafile, context: parity_context, log_level: "warn",
                                             on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
        api = nil
        f.add_module(name: "package", setup: ->(module_api) { api = module_api })
        answers = parity_shapes.each_slice(7).flat_map do |shapes|
          [parity_readers, {}].flat_map do |readers|
            options = { type: "schema", key: "parity", readers: readers }
            # One object matched twice, its first call and a later one, which read it differently.
            shapes.map { |shape| conditions = form.call(shape); 2.times.map { api[:match_conditions].call(conditions, {}, options) } } +
              [api[:match_conditions].call(form.call(shapes), {}, options)]
          end
        end
        [answers, diagnostics.tally]
      end
      symbols = run.call(->(shape) { shape })
      expect(run.call(->(shape) { text_keys(shape) })).to eq(symbols)
      expect(symbols[1].keys).to include("condition_unsupported")
    end

    it "makes no copy of attribute, reader and group leaves on each call" do
      _f, api, = setup_api
      copies = 0
      allow(Featurevisor::UnifiedConditions).to receive(:symbol_keys).and_wrap_original do |original, *arguments|
        copies += 1
        original.call(*arguments)
      end
      readers = { readers: { "input" => ->(path) { path == "age" ? 30 : Featurevisor::Conditions.missing_value } } }
      conditions = [
        "dutch",
        { "attribute" => "country", "operator" => "in", "value" => %w[nl be] },
        { "attribute" => "country", "operator" => "notEquals", "valueFrom" => { "input" => "absent" } },
        { "or" => [{ "input" => "age", "operator" => "greaterThan", "value" => 17 }, "nobody"] },
        { "not" => [{ "input" => "age", "operator" => "equals", "valueFrom" => { "attribute" => "country" } }] }
      ]
      expect(api[:match_conditions].call(conditions, {}, readers)).to be(true)
      # Only the first call reads a copy, the one its check makes.
      checked = copies
      expect(checked).to be_positive
      3.times { expect(api[:match_conditions].call(conditions, {}, readers)).to be(true) }
      expect(copies).to eq(checked)
      # Changed on a later call, the conditions answer as they are.
      conditions[1]["value"] = %w[be]
      expect(api[:match_conditions].call(conditions, {}, readers)).to be(false)
      expect(copies).to eq(checked)
    end

    it "matches a hash with keys of both kinds, or one that answers for keys it does not hold, as a copy" do
      _f, api, diagnostics = setup_api
      match = ->(conditions) { api[:match_conditions].call(conditions, {}) }
      both = [{ "attribute" => "country", :operator => "equals", "value" => "nl" }]
      expect(match.call(both)).to be(true)
      both[0]["value"] = "de"
      expect(match.call(both)).to be(false)
      # A hash with a default reads its default for a key it does not hold, which its copy does not.
      defaulted = Hash.new("x").merge("attribute" => "country", "operator" => "equals", "value" => "nl")
      expect(match.call(defaulted)).to be(true)
      identity = {}.compare_by_identity
      identity[+"attribute"] = "country"
      identity[+"operator"] = "equals"
      identity[+"value"] = "nl"
      expect(match.call(identity)).to be(true)
      expect(diagnostics).to eq([])
    end

    it "reads each call through its own readers when one scope is matched from several threads" do
      _f, api, = setup_api
      wrong = Queue.new
      api[:evaluate].call({ type: "schema", key: "s" }) do |scope|
        8.times.map do |index|
          Thread.new do
            readers = { "input" => ->(_path) { Thread.pass; index } }
            # Each thread its own conditions, a literal per leaf, so a leaf read through
            # another thread's readers answers wrong.
            own = [
              { "input" => "first", "operator" => "equals", "valueFrom" => { "input" => "expected" } },
              { "attribute" => "country", "operator" => "notEquals", "valueFrom" => { "input" => "second" } },
              { "or" => [{ "input" => "a", "operator" => "equals", "value" => index }, "nobody"] }
            ] + %w[b c].map { |path| { "input" => path, "operator" => "equals", "value" => index } }
            25.times { wrong << index unless scope.match_conditions(own, readers) }
          end
        end.each(&:join)
      end
      expect(wrong.size).to eq(0)
    end
  end
end
