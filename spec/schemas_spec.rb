require "featurevisor-schemas"
require "json"

RSpec.describe Featurevisor::Schemas do
  schemas_json = <<~JSON
    {
      "signUp": {"hash": "s1", "type": "object",
        "properties": {
          "username": {"type": "string", "minLength": 3, "annotations": {"title": "Username"}},
          "password": {"type": "string", "minLength": 8},
          "confirm": {"type": "string"},
          "city": {"type": "string"},
          "country": {"type": "string", "enum": ["nl", "de"]},
          "code": {"type": "string", "pattern": "^[A-Z]{2}$"},
          "tags": {"type": "array", "items": {"type": "string"}}
        },
        "required": ["username", "password"]},
      "spaced": {"hash": "p1", "type": "string", "pattern": "^a\\\\sb$"},
      "braces": {"hash": "b1", "type": "string", "pattern": "^a{$"},
      "dots": {"hash": "d1", "type": "string", "pattern": "^a.b$"},
      "hexless": {"hash": "h1", "type": "string", "pattern": "^\\\\h$"},
      "broken": {"hash": "x1", "type": "string", "pattern": "("}
    }
  JSON
  let(:diagnostics) { [] }
  let(:valid) { { "username" => "ada", "password" => "long enough", "confirm" => "long enough" } }

  def datafile(revision, schemas)
    %({"schemaVersion":"4","revision":"#{revision}","segments":{},"features":{},"variables":{},"schemas":#{schemas}})
  end

  def instance(schemas)
    Featurevisor.create_featurevisor(datafile: datafile("1", schemas), log_level: "warn",
                                     on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
  end

  let(:f) { instance(schemas_json) }

  Request = Struct.new(:username, :password)

  it "gives the context a module adds to mutations, issue entries and views, as it gives it to flags" do
    seen = []
    dutch = [{ attribute: "country", operator: "equals", value: "nl" }]
    sign_up = {
      signUp: {
        hash: "s1", type: "object",
        properties: { taxId: { type: "string" }, name: { type: "string" } }, required: [],
        mutations: [{ key: "dutch", conditions: dutch, operations: [{ op: "appendUnique", path: ["required"], value: "taxId" }] }],
        issues: [{ key: "noAda", conditions: ["dutch", { input: "name", operator: "equals", value: "Ada" }], path: "name", message: "Pick another name" }]
      }
    }
    content = { schemaVersion: "4", revision: "1", features: {}, variables: {}, segments: { dutch: { conditions: dutch } }, schemas: sign_up }
    geo = lambda do |options|
      seen << [options[:type], options[:key]]
      options.merge(context: options[:context].merge(country: "nl"))
    end
    instance = Featurevisor.create_featurevisor(datafile: JSON.generate(content), log_level: "fatal",
                                                modules: [{ name: "geo", before_evaluation: geo }])
    schemas = described_class.create(instance)
    codes = ->(result) { result.issues.map { |issue| [issue.code, issue.path.join(".")] } }

    # The entry about the name reads no field, so a missing VAT number does not hold it back.

    expect(codes.call(schemas.validate("signUp", { "name" => "Ada" }))).to eq([["required", "taxId"], ["refine", "name"]])
    expect(codes.call(schemas.validate("signUp", { "name" => "Ada", "taxId" => "x" }))).to eq([["refine", "name"]])
    expect(schemas.get("signUp").with_input({}).field("taxId").constraints.required).to be(true)
    # One evaluation per validation and per view, each the schema's own.
    expect(seen).not_to be_empty
    expect(seen.uniq).to eq([["schema", "signUp"]])
  end

  it "validates hashes with string or symbol keys, and structs" do
    schemas = described_class.create(f)
    expect(schemas.validate("signUp", valid)).to be_valid
    expect(schemas.valid?("signUp", { username: "ada", password: "long enough" })).to be(true)
    result = schemas.validate("signUp", Request.new("ad", "short"))
    expect(result.issues.map(&:code)).to eq(%w[minLength minLength])
    expect(schemas.validate("signUp", { "username" => 5, "password" => "long enough" }).issues.first.params[:received]).to eq("number")
  end

  it "raises from parse with the issues and flattens them" do
    schemas = described_class.create(f)
    expect(schemas.parse("signUp", valid)).to equal(valid)
    expect { schemas.parse("signUp", { "password" => "x" }) }.to raise_error(Featurevisor::Schemas::Error) { |error|
      expect(error.schema).to eq("signUp")
      expect(error.message).to eq('signUp: 2 issues. Username is required.')
      expect(error.flattened.field_errors["password"]).to eq(['Value at "password" must be at least 8 characters long (got 1).'])
    }
  end

  it "words issues from the form, the application and the translator" do
    schemas = described_class.create(f, messages: { required: "{title} is needed", minLength: ->(params, _info) { "At least #{params[:minLength]}" } })
    expect(schemas.validate("signUp", { "password" => "x" }).issues.map(&:message).sort).to eq(["At least 8", "Username is needed"])
    form = schemas.get("signUp", messages: { "password" => { minLength: "Use {minLength} characters or more" } })
    expect(form.validate({ "password" => "x" }).issues.map(&:message).sort).to eq(["Use 8 characters or more", "Username is needed"])
    translated = described_class.create(f, translate: ->(issue, _info) { issue.code == "required" ? "Vereist" : nil })
    expect(translated.validate("signUp", { "password" => "long enough" }).issues.first.message).to eq("Vereist")
  end

  it "runs refinements after the rules where they found nothing" do
    sign_up = described_class.create(f).get("signUp", refine: [
      Featurevisor::Schemas::Refinement.new(key: "passwordsMatch", path: "confirm", reads: ["password"], message: "Passwords must match",
                                            check: ->(value, info) { value == info.read("password") }),
      Featurevisor::Schemas::Refinement.new(key: "usernameFree", path: "username", check: ->(value, _info) { value != "taken" }),
      Featurevisor::Schemas::Refinement.new(key: "broken", path: "city", check: ->(_value, _info) { raise "down" })
    ])
    expect(sign_up.validate(valid)).to be_valid
    result = sign_up.validate({ "username" => "taken", "password" => "long enough", "confirm" => "other", "city" => "Utrecht" })
    expect(result.issues.map(&:code)).to eq(%w[refine refine refineError])
    expect(result.issues[0].message).to eq("Passwords must match")
    expect(result.issues[1].params).to eq({ refine: "usernameFree", title: "Username" })
    expect(result.issues[2].message).to eq('Value at "city" could not be checked.')
    # A rule's issue at the field, or in a field a check reads, holds the check back.
    held = sign_up.validate({ "username" => "ab", "password" => "short", "confirm" => "other" })
    expect(held.issues.map(&:code)).to eq(%w[minLength minLength])
  end

  it "runs a check without a path on the whole value, only when the value has no issue" do
    whole = Featurevisor::Schemas::Refinement.new(key: "total", check: ->(value, _info) { value["password"] == value["confirm"] })
    sign_up = described_class.create(f).get("signUp", refine: [whole])
    expect(sign_up.validate(valid).issues.map(&:code)).to eq([])
    expect(sign_up.validate(valid.merge("confirm" => "other")).issues.map { |issue| [issue.code, issue.path] }).to eq([["refine", []]])
    expect(sign_up.validate({ "username" => "ab", "password" => "long enough", "confirm" => "other" }).issues.map(&:code)).to eq(["minLength"])
  end

  it "looks up values and suggests choices from option sources" do
    cities = { "utrecht" => "Utrecht", "rotterdam" => "Rotterdam", "amsterdam" => "Amsterdam" }
    source = Featurevisor::Schemas::OptionSource.new(
      key: "cities", path: "city",
      search: ->(query, _info) { cities.select { |_, title| title.downcase.start_with?(query.downcase) }.map { |value, title| { value: value, title: title } } },
      lookup: ->(value, _info) { cities.key?(value) ? { title: cities[value] } : nil }
    )
    sign_up = described_class.create(f).get("signUp", option_sources: [source])
    city = sign_up.field("city")
    expect(city.can_search?).to be(true)
    expect(sign_up.field("username").can_search?).to be(false)
    suggestions = city.search("ut")
    expect(suggestions.map(&:value)).to eq(["utrecht"])
    expect(suggestions.first.title).to eq("Utrecht")
    expect(city.lookup("rotterdam").title).to eq("Rotterdam")
    expect(city.lookup("amstelveen")).to be_nil
    # The schema's own choices come first.
    expect(sign_up.field("country").lookup("nl").value).to eq("nl")
    result = sign_up.validate({ "username" => "ada", "password" => "long enough", "city" => "amstelveen" })
    expect(result.issues.map(&:code)).to eq(["enum"])
    expect(result.issues.first.params).to eq({ optionSource: "cities" })
    expect(result.issues.first.message).to eq('Value at "city" is not one of its choices.')
  end

  it "reads patterns as JavaScript does" do
    schemas = described_class.create(f)
    code = ->(text) { valid.merge("code" => text) }
    # Anchors are the start and end of the value, never of a line.
    expect(schemas.valid?("signUp", code.call("DE"))).to be(true)
    expect(schemas.valid?("signUp", code.call("DE\n"))).to be(false)
    expect(schemas.valid?("signUp", code.call("x\nDE"))).to be(false)
    # A whitespace class takes JavaScript's whitespace, such as a no break space and the BOM.
    expect(schemas.valid?("spaced", "a b")).to be(true)
    expect(schemas.valid?("spaced", "a﻿b")).to be(true)
    # A brace that starts no quantifier does not compile with the u flag, so it fails every value, as in JavaScript.
    expect(schemas.valid?("braces", "a{")).to be(false)
    # The u flag reads code points, so a dot takes an emoji whole.
    expect(schemas.valid?("dots", "a\u{1F600}b")).to be(true)
    # A dot refuses a carriage return, as JavaScript's does.
    expect(schemas.valid?("dots", "a\u0085b")).to be(true)
    expect(schemas.valid?("dots", "a\rb")).to be(false)
    # An escape without a meaning, such as \h, which is Onigmo's hex digit, does not compile with the u flag.
    expect(schemas.valid?("hexless", "h")).to be(false)
    expect(schemas.valid?("hexless", "a")).to be(false)
    # A pattern Ruby cannot compile fails every value, and says so once.
    expect(schemas.validate("broken", "a").issues.map(&:code)).to eq(["pattern"])
    schemas.validate("broken", "b")
    expect(diagnostics.count("schema_pattern_unsupported")).to eq(3)
  end

  it "reports a missing schema or field as an issue, once" do
    schemas = described_class.create(f)
    missing = schemas.validate("nothing", {})
    expect(missing.issues.map(&:code)).to eq(["schemaNotFound"])
    expect(missing.issues.first.message).to eq('Schema "nothing" was not found.')
    schemas.validate("nothing", {})
    expect(diagnostics.count("schema_not_found")).to eq(1)
    expect(schemas.get("signUp").field("address.city").validate("x").issues.first.params).to eq({ schema: "signUp", field: "address.city" })
    expect(schemas.keys).to eq(%w[braces broken dots hexless signUp spaced])
    expect(schemas.key?("signUp")).to be(true)
    expect(schemas.key?("nothing")).to be(false)
  end

  it "reads the current datafile and tells when a schema changes" do
    schemas = described_class.create(f)
    sign_up = schemas.get("signUp")
    expect(sign_up).to equal(schemas.get("signUp"))
    expect(sign_up.field("username")).to equal(sign_up.field("username"))
    changes = []
    stop = sign_up.subscribe { changes << 1 }
    expect(sign_up.field("username").constraints.min_length).to eq(3)
    # A datafile that leaves the schema alone changes nothing.
    f.set_datafile(datafile("2", "{}"))
    expect(changes).to be_empty
    f.set_datafile(datafile("3", '{"signUp":{"hash":"s2","type":"object","properties":{"username":{"type":"string","minLength":5}}}}'))
    expect(changes.length).to eq(1)
    expect(sign_up.field("username").constraints.min_length).to eq(5)
    expect(sign_up.validate({ "username" => "ada" }).issues.map(&:code)).to eq(["minLength"])
    stop.call
    f.set_datafile(datafile("4", '{"signUp":{"hash":"s3","type":"object"}}'))
    expect(changes.length).to eq(1)
  end

  it "follows a schema that references itself through the value, and fails a loop closed" do
    schemas = described_class.create(instance(<<~JSON))
      {"list": {"hash": "l1", "type": "array", "items": {"oneOf": [{"schema": "list"}, {"type": "string"}]}},
       "tree": {"hash": "t1", "oneOf": [{"schema": "tree"}, {"type": "string"}]}}
    JSON
    expect(schemas.valid?("list", ["a", ["b", ["c"]]])).to be(true)
    expect(schemas.validate("list", [1]).issues.map(&:code)).to eq(["oneOf"])
    # A reference back to its schema at the same value fails closed at once, so the branch that is the schema never passes.
    expect(schemas.validate("tree", "a").issues.map(&:code)).to eq(["oneOf"])
    expect(schemas.validate("tree", 1).issues.map(&:code)).to eq(["oneOf"])
    expect(diagnostics.count("schema_reference_depth")).to eq(1)
  end

  it "shares a Featurevisor instance between instances and closes cleanly" do
    first = described_class.create(f)
    second = described_class.create(f)
    expect(first.valid?("signUp", valid) && second.valid?("signUp", valid)).to be(true)
    first.close
    expect(second.valid?("signUp", valid)).to be(true)
    third = described_class.create(f)
    expect(third.valid?("signUp", valid)).to be(true)
    third.close
    expect(diagnostics).not_to include("duplicate_module")
  end

  it "passes over an application or form message that is neither text nor a function" do
    odd = described_class.create(f, messages: { required: 5, minLength: { text: "no" }, type: [], enum: false })
    expect(odd.validate("signUp", { "password" => "x" }).issues.map(&:message))
      .to eq(['Username is required.', 'Value at "password" must be at least 8 characters long (got 1).'])
    form = odd.get("signUp", messages: { "password" => { minLength: 3 } })
    expect(form.validate({ "username" => "ada", "password" => "x" }).issues.map(&:message))
      .to eq(['Value at "password" must be at least 8 characters long (got 1).'])
    # Text and a symbol still word the issue.
    expect(described_class.create(f, messages: { required: :Needed }).validate("signUp", {}).issues.first.message).to eq("Needed")
  end

  it "gives a field whose key starts with a digit the handle at gives" do
    schemas = described_class.create(instance('{"account":{"hash":"a1","type":"object","properties":{"2fa":{"type":"boolean"},"01":{"type":"string"},"3d":{"type":"string"}}}}'))
    account = schemas.get("account")
    expect(account.fields.map(&:name)).to eq(%w[01 2fa 3d])
    expect(account.fields).to eq(%w[01 2fa 3d].map { |key| account.field(key) })
    expect(account.fields.map { |field| field.equal?(account.field(field.name)) }).to all(be(true))
  end

  it "keeps a field named like a built in member of a hash when flattening issues" do
    schemas = described_class.create(instance('{"closed":{"hash":"c1","type":"object","properties":{"name":{"type":"string"}},"additionalProperties":false}}'))
    names = %w[constructor __proto__ to_s hash class default]
    result = schemas.validate("closed", names.to_h { |name| [name, 1] })
    flattened = result.flattened
    expect(flattened.field_errors.keys).to eq(names)
    expect(flattened.field_errors.values.map(&:length)).to all(eq(1))
    expect(flattened.field_errors["__proto__"]).to eq(['Value at "__proto__" is not allowed.'])
  end

  it "compiles a node once for every handle of the instance, views and fields of views included" do
    schemas = described_class.create(f)
    sign_up = schemas.get("signUp")
    engine = described_class.const_get(:Engine)
    values = valid.merge("tags" => %w[a b])
    sign_up.with_input(values).validate(values)
    sign_up.with_input(values).field("username").validate("ada")
    sign_up.field("tags[]").validate("x")
    compiled = 0
    allow(engine).to receive(:compile_node).and_wrap_original do |original, *arguments|
      compiled += 1
      original.call(*arguments)
    end
    3.times do
      sign_up.with_input(values).validate(values)
      sign_up.with_input(values).field("username").validate("ada")
      sign_up.field("tags[]").validate("x")
      schemas.get("signUp").field("tags[]").validate("y")
    end
    expect(compiled).to eq(0)
  end

  it "keeps compiled nodes across datafile changes that keep the schema entries, and drops those unused for two" do
    schemas = described_class.create(f)
    sign_up = schemas.get("signUp")
    engine = described_class.const_get(:Engine)
    sign_up.validate(valid)
    compiled = 0
    allow(engine).to receive(:compile_node).and_wrap_original do |original, *arguments|
      compiled += 1
      original.call(*arguments)
    end
    patch = ->(revision) { %({"schemaVersion":"4","revision":"#{revision}","segments":{},"features":{},"variables":{}}) }
    # A merge whose patch leaves the schemas section out keeps the entry objects.
    f.set_datafile(patch.call("2"))
    expect(sign_up.validate(valid)).to be_valid
    expect(compiled).to eq(0)
    # Unused through two changes, the node is gone and compiles again.
    f.set_datafile(patch.call("3"))
    f.set_datafile(patch.call("4"))
    expect(sign_up.validate(valid)).to be_valid
    expect(compiled).to be > 0
  end

  it "selects a oneOf branch by the value's kind, and by matches when kinds overlap" do
    schemas = described_class.create(instance(<<~JSON))
      {"nullable": {"hash": "n1", "oneOf": [{"type": "string", "minLength": 2}, {"type": "integer"}, {"const": null}]},
       "overlap": {"hash": "o1", "oneOf": [{"type": "number", "minimum": 5}, {"type": "integer"}]}}
    JSON
    expect(schemas.valid?("nullable", nil)).to be(true)
    expect(schemas.valid?("nullable", "ab")).to be(true)
    expect(schemas.validate("nullable", "a").issues.map(&:code)).to eq(["minLength"])
    expect(schemas.validate("nullable", true).issues.map(&:params)).to eq([{ matches: 0 }])
    expect(schemas.validate("overlap", 7).issues.map(&:params)).to eq([{ matches: 2 }])
    expect(schemas.valid?("overlap", 1)).to be(true)
  end

  it "validates from many threads at once" do
    sign_up = described_class.create(f).get("signUp")
    results = Array.new(8) do |index|
      Thread.new do
        Array.new(50) { |step| (index + step).even? ? sign_up.valid?(valid) : !sign_up.valid?({ "username" => "a", "password" => "b" }) }
      end
    end.flat_map(&:value)
    expect(results).to all(be(true))
  end
end
