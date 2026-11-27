require "featurevisor"

# match_conditions on the module API, as the JavaScript SDK's moduleConditions.spec.ts pins it.
RSpec.describe "match_conditions on the module API" do
  let(:datafile) do
    {
      schemaVersion: "4",
      revision: "1",
      segments: {
        dutch: { hash: "d1", conditions: [{ attribute: "country", operator: "equals", value: "nl" }] },
        payingDutch: { hash: "p1", conditions: { and: ["dutch", { feature: "paid" }] } }
      },
      features: { paid: { hash: "f1", bucketBy: "userId", traffic: [{ key: "everyone", conditions: "*", percentage: 100_000 }] } },
      variables: {}
    }
  end
  let(:diagnostics) { [] }

  def setup_api(modules = [])
    f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "error", context: { country: "nl" },
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
    modules.each { |mod| f.add_module(mod) }
    api = nil
    f.add_module(name: "@featurevisor/schemas", setup: ->(module_api) { api = module_api })
    api
  end

  it "answers attributes, segments and feature leaves with the instance's engine" do
    match = setup_api[:match_conditions]
    expect(match.call("*", {})).to be(true)
    expect(match.call([{ attribute: "country", operator: "equals", value: "nl" }], {})).to be(true)
    expect(match.call("dutch", { country: "de" })).to be(false)
    expect(match.call("payingDutch", {})).to be(true)
    expect(match.call({ not: [{ feature: "paid" }] }, {})).to be(false)
    # Conditions as JSON text, as Core writes them by default.
    expect(match.call('["dutch"]', {})).to be(true)
    expect(diagnostics).to eq([])
  end

  it "reads leaves only the package knows through its readers, and compares two reads" do
    match = setup_api[:match_conditions]
    value = { "accountType" => "business", "password" => "a", "confirm" => "a" }
    readers = { readers: { input: ->(path) { value.key?(path) ? value[path] : Featurevisor::Conditions.missing_value } } }
    expect(match.call({ and: ["dutch", { input: "accountType", operator: "equals", value: "business" }] }, {}, readers)).to be(true)
    same = { input: "confirm", operator: "equals", valueFrom: { input: "password" } }
    expect(match.call(same, {}, readers)).to be(true)
    value["confirm"] = "b"
    expect(match.call(same, {}, readers)).to be(false)
    # value is always a value, even an object naming a reader.
    value["confirm"] = "a"
    expect(match.call({ input: "confirm", operator: "equals", value: { input: "password" } }, {}, readers)).to be(false)
    # A pattern read from a value never runs, nor a source no reader answers.
    expect(match.call({ input: "confirm", operator: "matches", valueFrom: { input: "password" } }, {}, readers)).to be(false)
    expect(match.call({ input: "confirm", operator: "equals", valueFrom: { attribute: "country" } }, {}, readers)).to be(false)
    # Without a reader for its kind, a leaf does not match.
    expect(match.call({ input: "accountType", operator: "equals", value: "business" }, {})).to be(false)
    # Absent differs from null.
    expect(match.call({ input: "missing", operator: "notExists" }, {}, readers)).to be(true)
    expect(match.call({ input: "missing", operator: "isNull" }, {}, readers)).to be(false)
    # Without a value to compare, JavaScript compares with undefined, which only an absent read equals.
    value["nothing"] = nil
    expect(match.call({ input: "missing", operator: "equals" }, {}, readers)).to be(true)
    expect(match.call({ input: "nothing", operator: "equals" }, {}, readers)).to be(false)
    expect(match.call({ input: "nothing", operator: "notEquals" }, {}, readers)).to be(true)
    expect(match.call({ input: "nothing", operator: "equals", valueFrom: { input: "missing" } }, {}, readers)).to be(false)
  end

  it "gives feature leaves to modules as dependencies of the package's entry" do
    seen = []
    observer = { name: "observer", after_evaluation: ->(evaluation, options) { seen << [evaluation[:feature_key], options[:dependency_of]]; evaluation } }
    api = setup_api([observer])
    expect(api[:match_conditions].call([{ feature: "paid" }], {}, { type: "schema", key: "signUp" })).to be(true)
    expect(seen).to eq([["paid", { type: "schema", key: "signUp" }]])
  end

  it "reports evaluation_error for a condition that cannot be answered" do
    api = setup_api
    broken = { readers: { input: ->(_path) { raise "broken reader" } } }
    expect(api[:match_conditions].call({ input: "x", operator: "equals", value: 1 }, {}, broken)).to be(false)
    expect(diagnostics).to eq(["evaluation_error"])
  end
end
