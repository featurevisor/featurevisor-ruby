# frozen_string_literal: true

require "json"
require "benchmark"
require "featurevisor-schemas"

# What the deep review of 18 December 2026 found, each reproduced before it was fixed.
RSpec.describe "Featurevisor::Schemas deep review" do
  def datafile(schemas, revision = "1")
    JSON.generate(schemaVersion: "4", revision: revision, segments: {}, features: {}, variables: {}, schemas: schemas)
  end

  def schemas_for(schemas = nil, **named)
    Featurevisor::Schemas.create(Featurevisor.create_featurevisor(datafile: datafile(schemas || named), log_level: "fatal"))
  end

  let(:paths) { Featurevisor::Schemas.const_get(:Paths) }

  it "parses a long name that is not ASCII in time that grows with its length" do
    name = "é" * 200_000 + ".a"
    steps = nil
    expect(Benchmark.realtime { steps = paths.parse(name) }).to be < 2
    expect(steps.map(&:key)).to eq(["é" * 200_000, "a"])
    h = schemas_for(s: { hash: "h", type: "object", properties: { a: { type: "string" } } }).get("s")
    expect(Benchmark.realtime { h.from_form_data([[name, "x"]]) }).to be < 2
  end

  it "stops reading a name once it has more steps than the bound" do
    steps = paths.parse(("a." * 100_000) + "b", 256)
    expect(steps.length).to eq(257)
    expect(paths.parse("a[b][c].d").map(&:key)).to eq(%w[a b c d])
    expect(paths.parse("[[[[").length).to eq(1)
  end

  it "gives an issue a copy of the choices, so changing them changes no rule" do
    schemas = schemas_for(s: { hash: "h", type: "object", properties: { c: { type: "string", enum: %w[a b] } } })
    issue = schemas.validate("s", { "c" => "z" }).issues.first
    expect(issue.params[:options]).to eq(%w[a b])
    expect { issue.params[:options] << "z" }.to raise_error(FrozenError)
    expect(schemas.validate("s", { "c" => "z" }).valid?).to be(false)
    const = schemas_for(s: { hash: "h", type: "object", properties: { c: { const: { k: [1] } } } })
    wrong = const.validate("s", { "c" => 1 }).issues.first
    expect { wrong.params[:const][:k] << 2 }.to raise_error(FrozenError)
  end

  it "writes a result and an issue's params as JavaScript does" do
    schemas = schemas_for(s: { hash: "h", type: "object", properties: { c: { type: "string", minLength: 3, annotations: { title: "C" } } } })
    failed = schemas.validate("s", { "c" => "a" })
    json = JSON.parse(failed.to_json)
    expect(json.keys).to eq(["issues"])
    expect(failed.issues.first.as_json["params"]["title"]).to eq("C")
    passed = JSON.parse(schemas.validate("s", { "c" => "abc" }).to_json)
    expect(passed).to eq("value" => { "c" => "abc" })
  end

  it "labels a view's shared state before a read starts, so a context set during it is never taken for older" do
    s = { s: { hash: "h1", type: "object", properties: { city: { type: "string", enum: %w[a b] } },
               mutations: [{ key: "nl", conditions: [{ attribute: "country", operator: "equals", value: "nl" }],
                             operations: [{ op: "set", path: %w[properties city enum], value: %w[x y] }] }] } }
    f = Featurevisor.create_featurevisor(datafile: datafile(s), log_level: "fatal", context: { country: "de" })
    f.add_module({ name: "noop", before_evaluation: ->(options) { options } })
    handle = Featurevisor::Schemas.create(f).get("s")
    view = handle.with_input({})
    store = Featurevisor::Schemas.const_get(:Store)
    original = store.instance_method(:context_version)
    calls = 0
    store.send(:define_method, :context_version) do
      calls += 1
      f.set_context({ country: "nl" }) if calls == 2
      original.bind(self).call
    end
    begin
      first = view.field("city").options.map(&:value)
    ensure
      store.send(:define_method, :context_version, original)
    end
    later = view.field("city").options.map(&:value)
    expect(f.get_context).to eq(country: "nl")
    expect(later).to eq(%w[x y])
    expect(first).to eq(later)
  end

  it "reports again for a datafile set with the same revision" do
    seen = []
    f = Featurevisor.create_featurevisor(datafile: datafile(s: { hash: "h1", type: "string", frobnicate: 1 }), log_level: "debug",
                                         on_diagnostic: ->(d) { seen << d[:code] })
    handle = Featurevisor::Schemas.create(f).get("s")
    handle.validate("a")
    f.set_datafile(datafile(s: { hash: "h2", type: "string", frobnicate: 1 }))
    handle.validate("a")
    expect(seen.count("schema_keyword_unsupported")).to eq(2)
  end

  it "decides whether a oneOf of references is a list of constants at each call" do
    a = { hash: "a1", type: "object", properties: { c: { oneOf: [{ schema: "yes" }, { schema: "no" }] } } }
    f = Featurevisor.create_featurevisor(datafile: datafile(a: a, yes: { hash: "y1", const: "yes" }, no: { hash: "n1", const: "no" }), log_level: "fatal")
    handle = Featurevisor::Schemas.create(f).get("a")
    expect(handle.validate({ "c" => "maybe" }).issues.map(&:code)).to eq(["enum"])
    f.set_datafile(datafile(yes: { hash: "y2", type: "string", minLength: 3 }, no: { hash: "n2", type: "number" }))
    expect(handle.validate({ "c" => "maybe" }).issues).to be_empty
    expect(handle.validate({ "c" => "ye" }).issues.map(&:code)).to eq(["minLength"])
  end

  it "places no row far past the end of a list, and validates such a field on its own" do
    schemas = schemas_for(s: { hash: "h", type: "object", properties: { items: { type: "array", items: { type: "object", properties: { name: { type: "string", minLength: 3 } } } } } })
    view = schemas.get("s").with_input({ "items" => [] })
    result = nil
    expect(Benchmark.realtime { result = view.field("items.900000000.name").validate("a") }).to be < 1
    expect(result.issues.map(&:code)).to eq(["minLength"])
    expect(view.field("items.900000000.name").validate("abc").valid?).to be(true)
  end
end
