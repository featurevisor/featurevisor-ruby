# frozen_string_literal: true

require "json"
require "featurevisor-schemas"

# What round 1 of the tutorial loop changed in JavaScript, the parts a fixture does not pin.
RSpec.describe "Featurevisor::Schemas round one" do
  def datafile(schemas, segments = {})
    JSON.generate(schemaVersion: "4", revision: "1", segments: segments, features: {}, variables: {}, schemas: schemas)
  end

  def build(schemas = nil, segments: {}, context: {}, **named)
    f = Featurevisor.create_featurevisor(datafile: datafile(schemas || named, segments), context: context, log_level: "fatal")
    [f, Featurevisor::Schemas.create(f)]
  end

  it "gives a check's and a lookup's issue the title of a field only a mutation adds" do
    order = { hash: "o1", type: "object", properties: { business: { type: "boolean" } },
              mutations: [{ key: "business", conditions: [{ input: "business", operator: "equals", value: true }],
                            operations: [{ op: "set", path: %w[properties vatNumber], value: { type: "string", annotations: { title: "VAT number" } } }] }] }
    _f, s = build(order: order)
    handle = s.get("order", refine: [Featurevisor::Schemas::Refinement.new(key: "vatKnown", path: "vatNumber", check: ->(_v, _i) { false })])
    issues = handle.validate({ "business" => true, "vatNumber" => "NL1" }).issues
    expect(issues.map { |issue| [issue.code, issue.params, issue.message] }).to eq([["refine", { refine: "vatKnown", title: "VAT number" }, "VAT number is not valid."]])
    own = handle.with_input({ "business" => true, "vatNumber" => "NL1" }).field("vatNumber").validate("NL1").issues
    expect(own.map(&:params)).to eq([{ refine: "vatKnown", title: "VAT number" }])
  end

  it "lets a check fail with params that join its issue's and fill its message, and stops at the first that fails" do
    schema = { hash: "n1", type: "object", properties: { name: { type: "string", annotations: { title: "Name" } } } }
    _f, s = build(schema: schema)
    seen = []
    taken = Featurevisor::Schemas::Refinement.new(key: "taken", path: "name", message: "{name} is taken, try {suggestion}",
                              check: ->(v, _i) { seen << "taken"; { params: { name: v, suggestion: "#{v}2", refine: "no", title: "no" } } })
    after = Featurevisor::Schemas::Refinement.new(key: "after", path: "name", check: ->(_v, _i) { seen << "after"; false })
    handle = s.get("schema", refine: [taken, after])
    issues = handle.validate({ "name" => "ada" }).issues
    expect(issues.map { |issue| [issue.code, issue.params, issue.message] })
      .to eq([["refine", { name: "ada", suggestion: "ada2", refine: "taken", title: "Name" }, "ada is taken, try ada2"]])
    expect(seen).to eq(["taken"])
  end

  it "joins what checks and option sources read into reads and dependents" do
    returns = { hash: "r1", type: "object",
                properties: { orderId: { type: "string" },
                              items: { type: "array", items: { type: "object", properties: { sku: { type: "string" }, role: { type: "string" } } } } } }
    _f, s = build(returns: returns)
    handle = s.get("returns",
                   option_sources: [Featurevisor::Schemas::OptionSource.new(key: "orderItems", path: "items[].sku", reads: ["orderId"], lookup: ->(_v, _i) { true })],
                   refine: [Featurevisor::Schemas::Refinement.new(key: "oneAdmin", path: "items", reads: ["items[].role"], check: ->(_v, _i) { true })])
    expect(handle.reads).to eq(["orderId", "items[].role"])
    expect(handle.reads).to equal(handle.reads)
    expect(handle.dependents("orderId")).to eq(["items[].sku"])
    expect(handle.dependents("items.2.role")).to eq(["items"])
    expect(s.get("returns").reads).to eq([])
  end

  it "makes a version of what the rules read, never the context in clear" do
    sign_up = { hash: "s1", type: "object", properties: { displayName: { type: "string", maxLength: 10 } },
                mutations: [{ key: "paying", conditions: "payingAccounts",
                              operations: [{ op: "set", path: %w[properties displayName maxLength], value: 80 }] }] }
    segments = { payingAccounts: { conditions: JSON.generate([{ attribute: "plan", operator: "in", value: %w[paid enterprise] }]) } }
    f, s = build({ signUp: sign_up }, segments: segments, context: { plan: "free", email: "user-1@example.com" })
    handle = s.get("signUp")
    free = handle.version
    f.set_context({ locale: "nl" })
    expect(handle.version).to eq(free)
    f.set_context({ plan: "paid" })
    paid = handle.version
    expect(paid).not_to eq(free)
    f.set_context({ plan: "enterprise" })
    expect(handle.version).to eq(paid)
    view = handle.with_input({}, context: { email: "user-2@example.com", plan: "free" })
    expect(view.version).to eq(free)
    expect(view.version).not_to match(/example|free|paid/)
  end

  it "refuses an operation whose path reaches nothing, and lets a set add a key or an item at a list's end" do
    node = ->(operations) { { hash: "m1", type: "object", properties: { a: { type: "string" } }, required: ["a"], mutations: [{ key: "m", conditions: "*", operations: operations }] } }
    _f, s = build(bad: node.call([{ op: "set", path: %w[properties missing minLength], value: 2 }]),
                  good: node.call([{ op: "set", path: %w[properties b], value: { type: "string" } }, { op: "append", path: ["required"], value: "b" }]))
    expect(s.validate("bad", { "a" => "x" }).issues.map(&:code)).to eq(["refineError"])
    expect(s.validate("good", { "a" => "x" }).issues.map { |issue| [issue.code, issue.params[:key]] }).to eq([["required", "b"]])
  end

  it "fails a node closed whose conditions hold a construct the SDK does not read" do
    seen = []
    schema = { hash: "c1", type: "object", properties: { a: { type: "string" } },
               mutations: [{ key: "future", conditions: [{ attribute: "x", operator: "soundsLike", value: "y" }],
                             operations: [{ op: "set", path: %w[properties a minLength], value: 5 }] }] }
    f = Featurevisor.create_featurevisor(datafile: datafile(c: schema), log_level: "error", on_diagnostic: ->(d) { seen << [d[:code], d[:details]] })
    result = Featurevisor::Schemas.create(f).validate("c", { "a" => "x" })
    expect(result.issues.map(&:code)).to eq(["refineError"])
    expect(seen.length).to eq(1)
    expect(seen.first[0]).to eq("schema_keyword_unsupported")
    expect(seen.first[1][:keyword]).to eq("conditions")
    expect(seen.first[1][:construct]).to be_a(String)
  end

  it "counts what takes a value in progress, an empty list and a lost choice as missing" do
    schema = { hash: "p1", type: "object",
               properties: { name: { type: "string" }, tags: { type: "array", items: { type: "string" } }, plan: { type: "string", enum: %w[a b] },
                             address: { type: "object", properties: { city: { type: "string" } }, required: ["city"] } },
               required: %w[name tags plan address] }
    _f, s = build(p: schema)
    progress = s.get("p").with_input({ "name" => "Ada", "tags" => [], "plan" => "z" }).progress
    expect(progress.required).to eq(%w[name tags plan address.city])
    expect(progress.missing).to eq(%w[tags plan address.city])
  end

  it "leaves an optional object nobody filled in out, and starts it from a saved record only" do
    joint = { hash: "j1", type: "object",
              properties: { name: { type: "string" },
                            coApplicant: { type: "object", properties: { firstName: { type: "string", blank: "absent" }, sameAddress: { type: "boolean", annotations: { default: true } } },
                                           required: ["firstName"] } },
              required: ["name"] }
    _f, s = build(joint: joint)
    handle = s.get("joint")
    expect(handle.starting_values).to eq({})
    expect(handle.starting_values({ "name" => "Ada", "coApplicant" => { "firstName" => "Bea" } })).to eq({ "name" => "Ada", "coApplicant" => { "firstName" => "Bea", "sameAddress" => true } })
    expect(handle.validate({ "name" => "Ada", "coApplicant" => { "firstName" => "" } }).value).to eq({ "name" => "Ada" })
    expect(handle.from_form_data("name=Ada&coApplicant.firstName=")).to eq({ "name" => "Ada" })
  end

  it "keeps a list's minItems and maxItems in its constraints" do
    schema = { hash: "l1", type: "object", properties: { rows: { type: "array", items: { type: "string" }, minItems: 1, maxItems: 3 } } }
    _f, s = build(l: schema)
    expect(s.get("l").field("rows").constraints.as_json).to eq("multiple" => true, "minItems" => 1, "maxItems" => 3)
  end

  it "reads a key quoted in brackets as one key in form data and in field" do
    schema = { hash: "q1", type: "object", properties: { labels: { type: "object", additionalProperties: { type: "string" } } } }
    _f, s = build(q: schema)
    handle = s.get("q")
    expect(handle.from_form_data([['labels["member.joined"]', "yes"], ["labels.__proto__", "x"]])).to eq({ "labels" => { "member.joined" => "yes" } })
    expect(handle.field('labels["member.joined"]').validate("x").valid?).to be(true)
  end

  it "gives the module API the first construct in conditions the SDK does not know" do
    api = nil
    f = Featurevisor.create_featurevisor(datafile: datafile({}), log_level: "fatal", modules: [{ name: "probe", setup: ->(given) { api = given } }])
    find = api[:find_unsupported_condition]
    readers = { readers: { input: ->(_path) {} } }
    expect(find.call([{ attribute: "plan", operator: "equals", value: "paid" }], readers)).to be_nil
    expect(find.call([{ attribute: "plan", operator: "soundsLike", value: "paid" }], readers)).to be_a(String)
    expect(find.call(JSON.generate([{ attribute: "plan", operator: "soundsLike", value: "paid" }]), readers)).to be_a(String)
    # Text that is no JSON is a segment key, which every SDK knows, and a leaf the readers do not name is unknown.
    expect(find.call("paying", readers)).to be_nil
    expect(find.call([{ input: "name", operator: "equals", value: "a" }], { readers: {} })).to be_a(String)
    f.close
  end
end
