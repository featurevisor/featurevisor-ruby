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

  it "gives a key of an open object that key's dependents" do
    text = lambda do |minimum|
      { type: "object", properties: { text: { type: "string" }, note: { type: "string" } }, required: [],
        mutations: [{ key: "noted", conditions: [{ input: "text", operator: "exists" }],
                      operations: [{ op: "set", path: ["properties", "note", "minLength"], value: minimum }] }] }
    end
    _f, s = build(page: { hash: "p1", type: "object", required: ["titles"],
                          properties: { titles: { type: "object", properties: { en: { type: "string" } }, additionalProperties: text.call(2) },
                                        rows: { type: "array", items: { type: "object", additionalProperties: text.call(3) } } } })
    handle = s.get("page")

    expect(handle.dependents("titles.*.text")).to eq(["titles.*.note"])
    expect(handle.dependents("titles.nl.text")).to eq(["titles.nl.note"])
    expect(handle.dependents('titles["nl.be"].text')).to eq(['titles["nl.be"].note'])
    expect(handle.dependents("rows.1.nl.text")).to eq(["rows.1.nl.note"])
    expect(handle.field("titles").dependents("nl.text")).to eq(["nl.note"])
    # en is a field of its own, which none of the others' rules are about.
    expect(handle.dependents("titles.en.text")).to eq([])
  end

  it "asks a field of an optional open object whether a required key is asked for" do
    _f, s = build(page: { hash: "p2", type: "object",
                          properties: { titles: { type: "object", properties: { en: { type: "string" } },
                                                  additionalProperties: { type: "string" }, required: ["nl"] } } })
    handle = s.get("page")

    expect(handle.validate({})).to be_valid
    expect(handle.validate({ "titles" => { "en" => "Home" } }).issues.length).to eq(1)
    expect(handle.dependents("titles.en")).to eq(["titles.nl"])
    expect(handle.dependents("titles.de")).to eq(["titles.en", "titles.nl"])
  end

  it "counts progress inside an open object's values after the fields it lists" do
    label = { type: "object", properties: { text: { type: "string" } }, required: ["text"] }
    _f, s = build(titles: { hash: "t1", type: "object", properties: { en: label }, additionalProperties: label, required: ["en", "fr"] })
    progress = s.get("titles").with_input({ "nl" => { "text" => "Thuis" }, "de" => {}, "en" => {}, "nl.be" => {} }).progress

    expect(progress.required).to eq(["fr", "en.text", "de.text", "nl.text", '["nl.be"].text'])
    expect(progress.missing).to eq(["fr", "en.text", "de.text", '["nl.be"].text'])
  end

  it "counts progress inside a schema that holds itself at every depth" do
    _f, s = build(comment: { hash: "c1", type: "object", required: ["text"],
                             properties: { text: { type: "string" }, replies: { type: "array", items: { schema: "comment" } } } },
                  chain: { hash: "c2", type: "object", required: ["name", "next"],
                           properties: { name: { type: "string" }, next: { schema: "chain" } } })
    value = { "text" => "Hello", "replies" => [{ "replies" => [{ "text" => "Hi", "replies" => [{}] }] }] }

    expect(s.get("comment").with_input(value).progress.missing).to eq(["replies.0.text", "replies.0.replies.0.replies.0.text"])
    # One that always requires itself has no end, so what nothing was entered for is not followed.
    expect(s.get("chain").with_input({ "next" => { "name" => "b" } }).progress.missing).to eq(["name"])
  end

  it "names a list's item and an open object's value alike in rules, entries and checks" do
    whole = lambda do |name|
      { type: "object", properties: { by: { type: "string" } },
        issues: [{ key: "entry", conditions: [{ input: "by", operator: "equals", value: "entry" }], message: "#{name}, entry" }] }
    end
    _f, s = build(form: { hash: "f", type: "object",
                          properties: { rows: { type: "array", annotations: { title: "Rows" }, items: whole.call("{title}") },
                                        labels: { type: "object", additionalProperties: whole.call("{key}") } } })
    handle = s.get("form", refine: [
      schemas_module::Refinement.new(key: "row", path: "rows[]", check: ->(_v, _i) { false }, message: "{title}, check"),
      schemas_module::Refinement.new(key: "label", path: "labels.*", check: ->(_v, _i) { false }, message: "{key}, check")
    ], messages: { "rows[]" => { type: "{title}, rule" }, "labels.*" => { type: "{key}, rule" } })

    # An issue at a place holds back the checks of it, so each place has one.
    result = handle.validate({ "rows" => [1, { "by" => "entry" }, {}],
                               "labels" => { "nl" => 1, "a.b" => { "by" => "entry" }, "de" => {} } })

    expect(result.issues.map(&:message)).to eq(["Rows, rule", "Rows, entry", "nl, rule", "a.b, entry", "Rows, check", "de, check"])
  end

  it "words an item's check by its list's title" do
    text = { type: "string" }
    _f, s = build(form: { hash: "f", type: "object",
                          properties: { grid: { type: "array", annotations: { title: "Grid" }, items: { type: "array", items: text } },
                                        tags: { type: "array", items: text } },
                          mutations: [{ key: "titled", conditions: "*",
                                        operations: [{ op: "set", path: ["properties", "tags", "annotations"], value: { title: "Tags" } }] }] })
    refine = ["grid[][]", "tags[]"].map { |path| schemas_module::Refinement.new(key: path, path: path, check: ->(_v, _i) { false }, message: "{title} is refused") }
    handle = s.get("form", refine: refine)
    value = { "grid" => [["a"]], "tags" => ["a"] }
    said = ->(result) { result.issues.map(&:message) }

    expect(said.call(handle.validate(value))).to eq(["Grid is refused", "Tags is refused"])
    view = handle.with_input(value)
    expect(said.call(view.field("grid.0.0").validate("a"))).to eq(["Grid is refused"])
    expect(said.call(view.field("tags.0").validate("a"))).to eq(["Tags is refused"])
  end

  it "tells variants apart by schemas that hold their constants" do
    branch = lambda do |method, other|
      { type: "object", properties: { method: method, other => { type: "string" } }, required: ["method", other.to_s] }
    end
    _f, s = build(
      order: { hash: "f", type: "object", properties: { pay: { oneOf: [
        branch.call({ schema: "card", messages: { enum: "Pay by card or bank." } }, :token),
        branch.call({ schema: "bank" }, :iban)
      ] } } },
      card: { hash: "k1", type: "string", const: "card" },
      bank: { hash: "k2", type: "string", const: "bank", messages: { required: "Choose." } }
    )
    said = ->(pay) { s.validate("order", { "pay" => pay }).issues.map { |issue| [issue.path.join("."), issue.message] } }

    expect(said.call({ "method" => "card", "token" => "t" })).to eq([])
    expect(said.call({ "method" => "bank", "iban" => "i" })).to eq([])
    expect(said.call({ "method" => "bank" })).to eq([["pay.iban", 'Value at "pay.iban" is required.']])
    expect(said.call({ "method" => "cash" })).to eq([["pay.method", "Pay by card or bank."]])
    expect(s.get("order").field("pay.method").options.map(&:value)).to eq(%w[card bank])
  end

  it "still has a key added to an open object when the form opens again" do
    page = { type: "object", properties: { title: { type: "string", blank: "absent" } } }
    _f, s = build(form: { hash: "f", type: "object", properties: { cover: page, pages: { type: "object", additionalProperties: page } } })
    saved = { "cover" => { "title" => "" }, "pages" => { "en" => { "title" => "Hello" }, "nl" => { "title" => "" } } }

    expect(s.get("form").starting_values(saved)).to eq({ "pages" => saved["pages"] })
    expect(s.get("form").starting_values({ "pages" => { "nl" => {} } })).to eq({ "pages" => { "nl" => {} } })
  end

  it "asks for no other from a group nobody filled in, and does from one that is asked for" do
    group = ->(name) { { type: "object", properties: { name => { type: "string" } }, required: [name.to_s] } }
    _f, s = build(form: { hash: "f", type: "object",
                          properties: { code: { type: "string", blank: "absent" }, billing: group.call(:name),
                                        shipping: group.call(:street), contact: group.call(:phone) },
                          dependentRequired: { code: ["shipping"], billing: ["shipping"], shipping: ["contact"] } })
    untouched = { "billing" => {}, "shipping" => {}, "contact" => {} }

    [untouched, untouched.merge("code" => " ")].each do |value|
      result = s.validate("form", value)
      expect([result.value, result.issues]).to eq([{}, []])
    end
    issues = s.validate("form", untouched.merge("billing" => { "name" => "Ada" })).issues
    expect(issues.map { |issue| [issue.code, issue.path.join(".")] }).to eq([["required", "shipping.street"], ["required", "contact.phone"]])
  end

  it "asks nothing required of a field alone in an optional object without values" do
    inner = { type: "object", properties: { y: { type: "string" } }, required: ["y"] }
    _f, s = build(form: { hash: "f", type: "object", properties: { o: inner } })
    # Ruby has no public absent value, so the field's missing value is the engine's own marker.
    missing = schemas_module.const_get(:Values)::ABSENT
    [{ "o" => {} }, {}].each do |value|
      expect(s.get("form").with_input(value).field("o.y").validate(missing).issues).to eq([])
    end
  end

  it "has a required open key that holds an empty object" do
    _f, s = build(form: { hash: "f", type: "object", required: ["nl"], additionalProperties: { type: "object" } })
    expect(s.get("form").with_input({ "nl" => {} }).progress.missing).to eq([])
  end
end
