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
    # A pattern read from a value never runs.
    expect(match.call({ input: "confirm", operator: "matches", valueFrom: { input: "password" } }, {}, readers)).to be(false)
    # An attribute on the other side is read from the context, as any comparison reads it.
    expect(match.call({ input: "confirm", operator: "equals", valueFrom: { attribute: "country" } }, {}, readers)).to be(false)
    expect(match.call({ input: "confirm", operator: "equals", valueFrom: { attribute: "country" } }, { country: "a" }, readers))
      .to be(true)
    # A source neither the SDK nor a reader knows does not match, even under not.
    expect(match.call({ not: [{ input: "confirm", operator: "equals", valueFrom: { session: "id" } }] }, {}, readers)).to be(false)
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

  it "evaluates the entry with the modules a getter runs, and answers in one session" do
    before = []
    after = []
    geo = {
      name: "geo",
      before_evaluation: lambda do |options|
        before << [options[:type], options[:key], options[:context][:country]] if options[:key]
        # A module that adds context, as one reading a request's country would.
        options.merge(context: options[:context].merge(country: "nl"))
      end,
      after_evaluation: ->(evaluation, options) { after << [evaluation[:feature_key], options[:dependency_of]]; evaluation }
    }
    api = setup_api([geo])

    result = api[:evaluate].call({ type: "schema", key: "signUp", context: { country: "de" } }) do |scope|
      {
        country: scope.context[:country],
        dutch: scope.match_conditions("dutch"),
        paid: scope.match_conditions([{ feature: "paid" }]),
        paying_dutch: scope.match_conditions("payingDutch")
      }
    end

    expect(result).to eq(country: "nl", dutch: true, paid: true, paying_dutch: true)
    expect(before).to eq([["schema", "signUp", "de"]])
    # The feature is read once in the evaluation's session, for the entry.
    expect(after).to eq([["paid", { type: "schema", key: "signUp" }]])
  end

  it "parses JSON text once per datafile" do
    match = setup_api[:match_conditions]
    text = '{"attribute": "country", "operator": "equals", "value": "nl"}'
    allow(JSON).to receive(:parse).and_call_original

    expect(match.call(text, {})).to be(true)
    expect(match.call(text, { country: "de" })).to be(false)
    expect(JSON).to have_received(:parse).with(text, anything).once
  end

  it "reports JSON text that does not parse on every call, and does not match" do
    match = setup_api[:match_conditions]

    expect(match.call('{"attribute":', {})).to be(false)
    expect(match.call('{"attribute":', {})).to be(false)
    expect(diagnostics.count("conditions_parse_error")).to eq(2)
  end

  it "runs no evaluation phase for a module without hooks" do
    f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "fatal", context: { country: "nl" })
    f.add_module(name: "package", setup: ->(_api) {})
    manager = f.instance_variable_get(:@modules_manager)

    expect(manager.before_evaluation?).to be(false)
    expect(manager.after_evaluation?).to be(false)
    expect(f.is_enabled("paid")).to be(true)

    f.add_module(name: "observer", after_evaluation: ->(evaluation, _options) { evaluation })
    expect(manager.after_evaluation?).to be(true)
    expect(manager.before_evaluation?).to be(false)
    f.remove_module("observer")
    expect(manager.after_evaluation?).to be(false)
  end

  it "reports evaluation_error for a condition that cannot be answered" do
    api = setup_api
    broken = { readers: { input: ->(_path) { raise "broken reader" } } }
    expect(api[:match_conditions].call({ input: "x", operator: "equals", value: 1 }, {}, broken)).to be(false)
    expect(diagnostics).to eq(["evaluation_error"])
  end
end
