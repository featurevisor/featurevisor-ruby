# frozen_string_literal: true

require "json"
require "featurevisor-schemas"

# The wire shape, issues of one's own, constants and what a request cannot make the instance keep.
RSpec.describe "Featurevisor::Schemas API" do
  expected = JSON.parse(File.read(File.expand_path("../conformance/schemas-datafile.json", __dir__), encoding: "UTF-8"), max_nesting: false)
  let(:f) { Featurevisor.create_featurevisor(datafile: JSON.generate(expected["datafile"]), log_level: "fatal") }
  let(:s) { Featurevisor::Schemas.create(f) }

  it "writes issues, flattened issues, constraints, options and progress in the shape JavaScript does" do
    failing = expected["cases"].select { |entry| entry["context"] == {} && !entry["issues"].empty? }
    expect(failing).not_to be_empty
    failing.each do |entry|
      result = s.validate(entry["schema"], entry["value"])
      expect(JSON.parse(JSON.generate(result.issues))).to eq(entry["issues"])
      flat = JSON.parse(result.flattened.to_json)
      expect(flat.keys).to eq(%w[formErrors fieldErrors])
      expect(flat["formErrors"]).to eq(result.flattened.form_errors)
      expect(flat["fieldErrors"]).to eq(result.flattened.field_errors)
      expect(result.flattened.to_h).to eq(form_errors: result.flattened.form_errors, field_errors: result.flattened.field_errors)
    end
    sign_up = s.get("signUp")
    members = expected["members"]["signUp"]
    wanted = members["constraints"]
    sign_up.field_constraints.each { |name, value| expect(JSON.parse(value.to_json)).to eq(wanted[name]) }
    expect(JSON.parse(sign_up.field("displayName").constraints.to_json)).to eq("required" => true, "minLength" => 2, "maxLength" => 40)
    expect(JSON.parse(sign_up.options.first.to_json)).to eq(members["options"]["accountType"].first) if sign_up.options.any?
    expect(JSON.parse(sign_up.field("accountType").options.first.to_json)).to eq(members["options"]["accountType"].first)
    expect(JSON.parse(sign_up.progress.to_json)).to eq(members["progress"])
  end

  it "flattens, orders and builds issues of one's own" do
    mine = Featurevisor::Schemas::Issue.of("displayName", Featurevisor::Schemas::IssueCode::REFINE, "Taken")
    whole = Featurevisor::Schemas::Issue.of([], "refine", "Not now")
    expect(mine.path).to eq(["displayName"])
    expect(mine.schema).to eq("")
    expect(mine.params).to eq({})
    expect(JSON.parse(mine.to_json)).to eq("message" => "Taken", "path" => ["displayName"], "code" => "refine", "params" => {}, "schema" => "")
    result = s.validate("signUp", {})
    issues = Featurevisor::Schemas.order_issues(result.issues + [mine, whole], s.get("signUp"))
    flat = Featurevisor::Schemas.flatten_issues(issues)
    expect(flat.form_errors).to eq(["Not now"])
    expect(flat.field_errors["displayName"]).to include("Taken")
    expect(Featurevisor::Schemas::Issue.of("items.2.name", "x", "m").path).to eq(["items", 2, "name"])
  end

  it "names codes and render kinds as constants with the strings the wire has" do
    expect(Featurevisor::Schemas::IssueCode::REQUIRED).to eq("required")
    expect(Featurevisor::Schemas::IssueCode::EXCLUSIVE_MINIMUM).to eq("exclusiveMinimum")
    expect(Featurevisor::Schemas::IssueCode::ALL.length).to eq(21)
    expect(Featurevisor::Schemas::RenderAs::DATE_TIME).to eq("date-time")
    expect(Featurevisor::Schemas::RenderAs::ALL.length).to eq(10)
    expect(s.get("signUp").render_as).to eq(Featurevisor::Schemas::RenderAs::OBJECT)
  end

  it "keeps nothing for a key the datafile lacks" do
    store = s.send(:store)
    5000.times do |index|
      s.validate("missing#{index}", {})
      s.get("missing#{index}").with_input({}).constraints
      s.get("missing#{index}").progress
    end
    facts = store.instance_variable_get(:@facts)
    expect(facts.values.map(&:size).max || 0).to eq(0)
    expect(store.instance_variable_get(:@reported).size).to be <= 1024
    expect(s.instance_variable_get(:@handles).size).to eq(0)
  end

  it "has can_search? where it had searchable?" do
    expect(s.get("signUp").can_search?).to be(false)
    expect(s.get("signUp")).not_to respond_to(:searchable?)
  end

  it "makes no evaluation options for a schema whose rules read nothing, and does when a module asks" do
    expect(f).not_to receive(:get_evaluation_dependencies)
    expect(s.validate("address", { "city" => "Amsterdam" }).value).to be_a(Hash)
  end

  it "gives a module that changes the options before an evaluation the options it changes" do
    seen = []
    watched = Featurevisor.create_featurevisor(datafile: JSON.generate(expected["datafile"]), log_level: "fatal",
                                               modules: [{ name: "watch", before_evaluation: ->(options) { seen << options[:type]; options } }])
    Featurevisor::Schemas.create(watched).validate("signUp", {})
    expect(seen).to eq(["schema"])
  end

  it "reads a value as given when it is plain, and as a copy when it is not" do
    given = { "displayName" => "Ada", "accountType" => "personal" }.freeze
    expect(s.validate("signUp", given).value).to equal(given)
    symbols = { displayName: "Ada", accountType: "personal" }
    result = s.validate("signUp", symbols)
    expect(result.valid?).to be(true)
    expect(symbols).to eq(displayName: "Ada", accountType: "personal")
  end

  it "words a field the same from a form's messages written out or nested" do
    schemas = { s: { hash: "h", type: "object",
                     properties: { address: { type: "object", properties: { city: { type: "string", minLength: 3 } } },
                                   rows: { type: "array", items: { type: "object", properties: { name: { type: "string", minLength: 3 } } } } } } }
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(schemaVersion: "4", revision: "1", segments: {}, features: {}, variables: {}, schemas: schemas), log_level: "fatal")
    s = Featurevisor::Schemas.create(f)
    value = { "address" => { "city" => "a" }, "rows" => [{ "name" => "b" }, { "name" => "c" }] }
    flat = s.get("s", messages: { "address.city" => { minLength: "Flat city" }, "rows[].name" => { minLength: "Flat row" } })
    nested = s.get("s", messages: { address: { city: { minLength: "Flat city" } }, rows: { "[]": { name: { minLength: "Flat row" } } } })
    mixed = s.get("s", messages: { address: { "city" => { minLength: "Flat city" } }, "rows.[].name" => { minLength: "Flat row" } })
    wanted = ["Flat city", "Flat row", "Flat row"]
    [flat, nested, mixed].each { |handle| expect(handle.validate(value).issues.map(&:message).sort).to eq(wanted.sort) }
  end

  it "reads a raw body in the order posted, with plus signs, bad escapes and bytes that are not UTF-8" do
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(schemaVersion: "4", revision: "1", segments: {}, features: {}, variables: {},
                                                                 schemas: { s: { hash: "h", type: "object", properties: { a: { type: "string" }, b: { type: "string" }, c: { type: "string" } } } }), log_level: "fatal")
    handle = Featurevisor::Schemas.create(f).get("s")
    expect(handle.from_form_data("a=x+y&&b=%zz%41&c=%FF")).to eq("a" => "x y", "b" => "%zzA", "c" => "\uFFFD")
    expect { handle.from_form_data(nil) }.to raise_error(ArgumentError)
  end
end
