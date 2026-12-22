# frozen_string_literal: true

require "json"
require "featurevisor-schemas"

# What the shared fixtures cannot hold of a handle: when its checks run, dependents, subscribers and paths.
RSpec.describe "Featurevisor::Schemas handle" do
  def datafile(schemas, segments = {})
    JSON.generate(schemaVersion: "4", revision: "1", segments: segments, features: {}, variables: {}, schemas: schemas)
  end

  def build(schemas = nil, segments: {}, context: {}, diagnostics: nil, **named)
    options = { datafile: datafile(schemas || named, segments), context: context, log_level: diagnostics ? "error" : "fatal" }
    options[:on_diagnostic] = ->(d) { diagnostics << d[:code] } if diagnostics
    f = Featurevisor.create_featurevisor(**options)
    [f, Featurevisor::Schemas.create(f)]
  end

  let(:schemas_module) { Featurevisor::Schemas }

  it "runs no check in a variant the context does not offer" do
    variant = ->(kind, extra = {}) { { type: "object", properties: { method: { const: kind } }.merge(extra), required: ["method"] } }
    order = { hash: "v1", type: "object",
              properties: { payment: { type: "object", oneOf: [variant.call("card", token: { type: "string" }), variant.call("paypal")] } },
              mutations: [{ key: "invoice", conditions: [{ attribute: "accountType", operator: "equals", value: "business" }],
                            operations: [{ op: "append", path: %w[properties payment oneOf], value: variant.call("invoice", vatNumber: { type: "string" }) }] }] }
    calls = []
    check = schemas_module::Refinement.new(key: "vatValid", path: "payment.vatNumber", check: ->(vat, _i) { calls << vat; false })
    value = { "payment" => { "method" => "invoice", "vatNumber" => "NL1" } }
    _f, s = build(order: order)
    s.get("order", refine: [check]).validate(value)
    expect(calls).to eq([])
    _f, s = build({ order: order }, context: { accountType: "business" })
    expect(s.get("order", refine: [check]).validate(value).issues.map(&:code)).to eq(["refine"])
    expect(calls).to eq(["NL1"])
  end

  it "lists the other rows' fields among the dependents of a field a check reads across rows, in one frozen list" do
    returns = { hash: "r1", type: "object",
                properties: { orderId: { type: "string" }, items: { type: "array", items: { type: "object", properties: { sku: { type: "string" }, role: { type: "string" } } } } } }
    _f, s = build(returns: returns)
    handle = s.get("returns", refine: [
      schemas_module::Refinement.new(key: "uniqueSku", path: "items[].sku", reads: ["items[].sku"], check: ->(_v, _i) { true }),
      schemas_module::Refinement.new(key: "skuForRole", path: "items[].role", reads: ["items[].sku"], check: ->(_v, _i) { true }),
      schemas_module::Refinement.new(key: "self", path: "orderId", reads: ["orderId"], check: ->(_v, _i) { true })
    ])
    expect(handle.dependents("items.1.sku")).to eq(["items[].sku", "items[].role"])
    expect(handle.dependents("items[].sku")).to eq(["items[].sku", "items[].role"])
    expect(handle.dependents("orderId")).to eq([])
    list = handle.dependents("items.1.sku")
    expect(list).to be_frozen
    expect(handle.dependents("items.7.sku")).to equal(list)
  end

  context "with checks in code around a field" do
    let(:contacts) do
      { hash: "c1", type: "object",
        properties: { contact: { type: "string" }, summary: { type: "string" },
                      invites: { type: "array", items: { type: "object", properties: { name: { type: "string" }, email: { type: "string" } } } },
                      lines: { type: "array", items: { type: "object", properties: { qty: { type: "integer" } } } },
                      emergencyContacts: { type: "array", items: { type: "object", properties: { primary: { type: "boolean" } } } } } }
    end
    let(:handle) do
      _f, s = build(contacts: contacts)
      refinement = ->(key, path, reads, &check) { schemas_module::Refinement.new(key: key, path: path, reads: reads, check: check) }
      s.get("contacts", refine: [
        refinement.call("uniqueEmail", "invites[].email", ["invites[].email"]) { |_v, _i| true },
        refinement.call("total", "summary", ["lines"]) { |_v, _i| true },
        refinement.call("onePrimary", "emergencyContacts", ["emergencyContacts[].primary"]) { |rows, _i| rows.count { |row| row["primary"] } == 1 },
        refinement.call("rowFits", "emergencyContacts[]", ["emergencyContacts[].primary"]) { |row, _i| !row["primary"].nil? },
        refinement.call("needsContact", "emergencyContacts", ["contact"]) { |_v, _i| false }
      ])
    end

    it "runs on a field's handle a check that reads only inside the field" do
      rows = [{ "primary" => true }, { "primary" => true }]
      expect(handle.field("emergencyContacts").validate(rows).issues.map(&:code)).to eq(["refine"])
      expect(handle.field("emergencyContacts").validate([{ "primary" => true }]).issues).to be_empty
      # A row's handle does not hold the other rows that a read of [] names, so it runs none of them.
      expect(handle.field("emergencyContacts").validate([{ "primary" => true }, {}]).issues.map(&:path)).to eq([[1]])
      expect(handle.field("emergencyContacts.1").validate({}).issues).to be_empty
    end

    it "lists what a check reads around a field among its dependents" do
      expect(handle.dependents("lines.0.qty")).to eq(["summary"])
    end

    it "keeps the dependent that names other rows beside the row's own" do
      expect(handle.dependents("invites.0")).to eq(["invites[].email"])
      expect(handle.dependents("invites.0.name")).to eq([])
    end
  end

  it "fails a check closed whose params are not JSON values, naming the param" do
    seen = []
    schema = { hash: "n1", type: "object", properties: { name: { type: "string" } } }
    _f, s = build({ n: schema }, diagnostics: seen)
    check = ->(params) { schemas_module::Refinement.new(key: "taken", path: "name", message: "{name} is taken", check: ->(_v, _i) { { params: params } }) }
    ok = s.get("n", refine: [check.call({ name: "ada", list: [1, nil, true], deep: { a: 1.5 } })]).validate({ "name" => "ada" }).issues
    expect(ok.map(&:code)).to eq(["refine"])
    expect(seen).to eq([])
    bad = s.get("n", refine: [check.call({ name: "ada", when: Time.now })]).validate({ "name" => "ada" }).issues
    expect(bad.map(&:code)).to eq(["refineError"])
    expect(seen).to eq(["schema_check_error"])
    nan = s.get("n", refine: [check.call({ amount: Float::NAN })]).validate({ "name" => "ada" }).issues
    expect(nan.map(&:code)).to eq(["refineError"])
  end

  it "lets an error thrown while wording a check's issue reach the caller" do
    seen = []
    schema = { hash: "n1", type: "object", properties: { name: { type: "string" } } }
    _f, s = build({ n: schema }, diagnostics: seen)
    handle = s.get("n", messages: { name: { refine: ->(_params, _info) { raise "no words" } } },
                        refine: [schemas_module::Refinement.new(key: "taken", path: "name", check: ->(_v, _i) { false })])
    expect { handle.validate({ "name" => "ada" }) }.to raise_error(RuntimeError, "no words")
    expect(seen).to eq([])
  end

  it "calls a subscriber when the version changes, a context its rules read included" do
    sign_up = { hash: "s1", type: "object", properties: { name: { type: "string", maxLength: 10 } },
                mutations: [{ key: "paying", conditions: "paying", operations: [{ op: "set", path: %w[properties name maxLength], value: 80 }] }] }
    segments = { paying: { conditions: JSON.generate([{ attribute: "plan", operator: "equals", value: "paid" }]) } }
    f, s = build({ signUp: sign_up }, segments: segments, context: { plan: "free" })
    calls = 0
    stop = s.get("signUp").subscribe { calls += 1 }
    f.set_context({ locale: "nl" })
    expect(calls).to eq(0)
    f.set_context({ plan: "paid" })
    expect(calls).to eq(1)
    stop.call
    f.set_context({ plan: "free" })
    expect(calls).to eq(1)
  end

  it "takes a whole number as a row's index in field" do
    schema = { hash: "l1", type: "object", properties: { rows: { type: "array", items: { type: "object", properties: { name: { type: "string" } } } } } }
    _f, s = build(l: schema)
    expect(s.get("l").field("rows").field(2).path).to eq("rows.2")
  end

  it "names the first unknown key of a construct in order of code points" do
    api = nil
    Featurevisor.create_featurevisor(datafile: datafile({}), log_level: "fatal", modules: [{ name: "probe", setup: ->(given) { api = given } }])
    found = api[:find_unsupported_condition].call([{ attribute: "plan", operator: "equals", value: "x", zebra: 1, alpha: 2 }], { readers: {} })
    expect(found).to eq("key alpha")
  end

  it "quotes a key a path would read otherwise in the path it writes" do
    written = ->(path) { schemas_module::Issue.of(path, "", "").field }
    expect(written.call(["labels", "member.joined"])).to eq('labels["member.joined"]')
    expect(written.call(["items", 2, "name"])).to eq("items.2.name")
    expect(written.call(["labels", "2024"])).to eq('labels["2024"]')
    # As JavaScript quotes them, so no port writes a key differently.
    { "a.b&c" => '["a.b&c"]', "a.<b>" => '["a.<b>"]', "a./b" => '["a./b"]', "é.ü" => '["é.ü"]', "a.\u2028b" => "[\"a.\u2028b\"]",
      "a.\x7fb" => "[\"a.\x7fb\"]", "a.\nb" => '["a.\nb"]', "a.\x01b" => '["a.\u0001b"]' }.each { |key, text| expect(written.call([key])).to eq(text) }
  end
end
