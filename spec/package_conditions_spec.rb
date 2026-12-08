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
    expect(supported).to have_received(:find_unsupported_condition).exactly(3).times
    # An object made for each call is a new object, checked again.
    2.times { expect(api[:match_conditions].call(dutch.dup, {})).to be(true) }
    expect(supported).to have_received(:find_unsupported_condition).exactly(5).times
    # Each check is kept by its object's identity, and with symbol keys matches the object itself.
    expect(object_checks(f).keys.count { |kept| kept.equal?(known) }).to eq(1)
    expect(object_checks(f)[known].first).to equal(known)
    expect(object_checks(f)[known.dup]).to be_nil
    # A new datafile lets go of them, and checks again.
    f.set_datafile(f.instance_variable_get(:@datafile).get_datafile.merge(revision: "2"))
    expect(checks(f)).to be_empty
    expect(object_checks(f)).to be_empty
    expect(api[:match_conditions].call(known, {})).to be(true)
    expect(supported).to have_received(:find_unsupported_condition).exactly(6).times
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

  it "never clears its checks wholesale, and reports each construct once past their bound" do
    f, api, diagnostics = setup_api
    stub_const("Featurevisor::PackageConditions::CHECKS_LIMIT", 3)
    texts = 6.times.map { |index| JSON.generate([unknown_operator.merge(value: index.to_s)]) }
    2.times do
      texts.each { |text| expect(api[:match_conditions].call(text, {}, { type: "schema", key: "signUp" })).to be(false) }
    end
    expect(checks(f).size).to eq(3)
    # Conditions given as objects are bounded apart.
    objects = 6.times.map { |index| [unknown_operator.merge(value: index.to_s)] }
    2.times do
      objects.each { |conditions| expect(api[:match_conditions].call(conditions, {}, { type: "schema", key: "signUp" })).to be(false) }
    end
    expect(object_checks(f).size).to eq(3)
    expect(object_checks(f).keys).to all(satisfy { |kept| objects.any? { |conditions| conditions.equal?(kept) } })
    # The report key holds no conditions text, so one construct for one entry is reported once.
    expect(codes(diagnostics)).to eq(["condition_unsupported"])
    expect(f.instance_variable_get(:@datafile).instance_variable_get(:@package_reports).size).to eq(1)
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
end
