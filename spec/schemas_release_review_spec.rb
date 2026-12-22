require "featurevisor-schemas"
require "json"
require "stringio"

# What the release review of the schemas package found, and the fixes JavaScript took before its release.
RSpec.describe "Featurevisor::Schemas release review" do
  let(:diagnostics) { [] }

  def datafile(schemas, revision = "1", segments = {})
    JSON.generate(schemaVersion: "4", revision: revision, segments: segments, features: {}, variables: {}, schemas: schemas)
  end

  # The schemas as a hash or as keywords, with a context and a revision.
  def build(schemas = nil, context: {}, revision: "1", **keyed)
    schemas ||= keyed
    f = Featurevisor.create_featurevisor(datafile: datafile(schemas, revision), context: context, log_level: "warn",
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
    [f, Featurevisor::Schemas.create(f)]
  end

  def codes
    diagnostics.map { |diagnostic| diagnostic[:code] }
  end

  describe "a schema referenced twice" do
    let(:address) do
      { hash: "a1", type: "object", required: ["city"],
        properties: { city: { type: "string", minLength: 2 }, kind: { type: "string", enum: %w[home work] } } }
    end

    it "describes every field that references it, not only the first" do
      _f, schemas = build(address: address,
                          checkout: { hash: "c1", type: "object", required: %w[billing shipping],
                                      properties: { billing: { schema: "address" }, shipping: { schema: "address" } } })
      checkout = schemas.get("checkout")
      expect(checkout.field_constraints.keys).to eq(%w[billing billing.city billing.kind shipping shipping.city shipping.kind])
      expect(checkout.field_constraints["shipping.city"].min_length).to eq(2)
      expect(checkout.field_constraints["shipping.city"].required).to be(true)
      expect(checkout.field_options["shipping.kind"].map(&:value)).to eq(%w[home work])
      expect(checkout.field_options["billing.kind"].map(&:value)).to eq(%w[home work])
    end

    it "lists the choices of two branches that name one schema" do
      _f, schemas = build(kind: { hash: "k1", type: "string", enum: %w[a b] },
                          subject: { hash: "s1", oneOf: [{ schema: "kind" }, { schema: "kind" }] })
      expect(schemas.get("subject").options.map(&:value)).to eq(%w[a b])
    end

    it "stops where a schema comes back to itself" do
      _f, schemas = build(tree: { hash: "t1", type: "object", properties: { name: { type: "string" }, child: { schema: "tree" } } },
                          lists: { hash: "l1", type: "array", items: { schema: "lists" } })
      expect(schemas.get("tree").field_constraints.keys).to eq(%w[name child])
      expect(schemas.get("lists").render_as).to eq("list")
      expect(schemas.get("lists").options).to eq([])
    end
  end

  it "fails every value of a type it does not know, with a type issue" do
    _f, schemas = build(none: { hash: "n1", type: "null" }, odd: { hash: "o1", type: "constructor" }, numeric: { hash: "x1", type: 5 })
    %w[none odd numeric].each do |key|
      [nil, "a", 1, [], {}].each do |value|
        expect(schemas.validate(key, value).issues.map(&:code)).to eq(["type"]), "#{key} #{value.inspect}"
      end
    end
    expect(schemas.validate("odd", "a").issues.first.params).to eq({ type: "constructor", received: "string" })
  end

  it "requires every key required lists, with or without properties" do
    _f, schemas = build(bare: { hash: "b1", type: "object", required: ["a"] },
                        open: { hash: "o1", type: "object", additionalProperties: { type: "string" }, required: ["en"] })
    expect(schemas.validate("bare", {}).issues.map { |issue| [issue.code, issue.path] }).to eq([["required", ["a"]]])
    expect(schemas.validate("open", { "nl" => "Hallo" }).issues.map { |issue| [issue.code, issue.path] }).to eq([["required", ["en"]]])
    expect(schemas.get("open").field("en").constraints.required).to be(true)
    expect(schemas.get("open").field("nl").constraints.required).to be(false)
  end

  it "words a missing key with the title of a field it has, and without one for a key it lacks" do
    _f, schemas = build(subject: { hash: "s1", type: "object", required: %w[name ghost],
                                   properties: { name: { type: "string", annotations: { title: "Name" } } } })
    issues = schemas.validate("subject", {}).issues
    expect(issues.map(&:message)).to eq(["Name is required.", "Value at \"ghost\" is required."])
    expect(issues.first.params).to eq({ key: "name", title: "Name" })
  end

  describe "a field the schema lacks" do
    it "reports its own issue, and a missing schema only when the schema is missing" do
      _f, schemas = build(subject: { hash: "s1", type: "object", properties: { a: { type: "string" } } })
      result = schemas.get("subject").field("nope").validate("x")
      expect(result.issues.map(&:code)).to eq(["schemaNotFound"])
      expect(result.issues.first.params).to eq({ schema: "subject", field: "nope" })
      expect(codes).to eq([])

      expect(schemas.get("absent").validate("x").issues.map(&:params)).to eq([{ schema: "absent" }])
      schemas.get("absent").validate("y")
      expect(codes).to eq(["schema_not_found"])
    end

    it "reports a schema missing again after the datafile changes" do
      f, schemas = build({})
      schemas.validate("absent", 1)
      schemas.validate("absent", 1)
      f.set_datafile(datafile({}, "2"))
      schemas.validate("absent", 1)
      expect(codes).to eq(%w[schema_not_found schema_not_found])
    end

    it "keeps no handle for a key the datafile lacks" do
      _f, schemas = build(subject: { hash: "s1", type: "string" })
      schemas.get("absent")
      schemas.get("subject")
      expect(schemas.instance_variable_get(:@handles).keys).to eq(["subject"])
      expect(schemas.get("subject")).to equal(schemas.get("subject"))
    end
  end

  it "gives the translator the mutation an issue names" do
    seen = []
    f = Featurevisor.create_featurevisor(datafile: datafile(
      { subject: { hash: "s1", type: "object", properties: { code: { type: "string" } },
                   mutations: [{ key: "strict", conditions: [{ attribute: "mode", operator: "equals", value: "strict" }],
                                 operations: [{ op: "set", path: %w[properties code minLength], value: 5 }] }] } }
    ), context: { mode: "strict" }, log_level: "fatal")
    schemas = Featurevisor::Schemas.create(f, translate: lambda { |issue, _info|
      seen << [issue.code, issue.mutation]
      "translated #{issue.mutation}"
    })
    result = schemas.validate("subject", { "code" => "ab" })
    expect(seen).to eq([["minLength", "strict"]])
    expect(result.issues.map(&:message)).to eq(["translated strict"])
  end

  describe "diagnostics" do
    let(:tree) { { tree: { hash: "t1", type: "array", items: { schema: "tree" } } } }

    def nested(levels)
      levels.times.reduce([]) { |value, _| [value] }
    end

    it "fails a value nested past 128 references closed, saying so once per datafile" do
      f, schemas = build(tree)
      expect(schemas.valid?("tree", nested(128))).to be(true)
      expect(codes).to eq([])
      3.times { expect(schemas.validate("tree", nested(129)).issues.map(&:code)).to eq(["refineError"]) }
      expect(diagnostics.map { |diagnostic| diagnostic.slice(:level, :code, :message, :details) }).to eq([{
        level: "error", code: "schema_reference_depth", details: { schemaKey: "tree" },
        message: 'Schema "tree" fails the value closed, since its references nest more than 128 deep in the value, or come back to it at the same value.'
      }])
      f.set_datafile(datafile(tree, "2"))
      schemas.validate("tree", nested(129))
      expect(codes).to eq(%w[schema_reference_depth schema_reference_depth])
    end

    it "reports a pattern and a mutation that fail closed once per datafile" do
      content = { subject: { hash: "s1", type: "string", pattern: "(" } }
      f, schemas = build(content)
      2.times { schemas.valid?("subject", "a") }
      f.set_datafile(datafile(content, "2"))
      2.times { schemas.valid?("subject", "a") }
      expect(codes).to eq(%w[schema_pattern_unsupported schema_pattern_unsupported])
    end

    it "reports a check that raises once per schema and check, with its path, and fails the value closed" do
      content = { signUp: { hash: "s1", type: "object", properties: { name: { type: "string" } } } }
      f, schemas = build(content)
      boom = RuntimeError.new("boom")
      refine = [Featurevisor::Schemas::Refinement.new(key: "taken", path: "name", check: ->(_value, _info) { raise boom }),
                Featurevisor::Schemas::Refinement.new(key: "whole", check: ->(_value, _info) { raise "again" })]
      handle = schemas.get("signUp", refine: refine)
      3.times { expect(handle.validate({ "name" => "ada" }).issues.map(&:code)).to eq(%w[refineError refineError]) }
      expect(diagnostics.map { |diagnostic| diagnostic.slice(:level, :code, :message, :details) }).to eq([
        { level: "error", code: "schema_check_error", details: { schemaKey: "signUp", check: "taken", path: "name" },
          message: 'Check "taken" of schema "signUp" threw or rejected, so the value it checks fails closed.' },
        { level: "error", code: "schema_check_error", details: { schemaKey: "signUp", check: "whole", path: "" },
          message: 'Check "whole" of schema "signUp" threw or rejected, so the value it checks fails closed.' }
      ])
      expect(diagnostics.first[:originalError]).to equal(boom)
      f.set_datafile(datafile(content, "2"))
      handle.validate({ "name" => "ada" })
      expect(codes.length).to eq(4)
    end

    it "reports an option source's lookup that raises" do
      _f, schemas = build(signUp: { hash: "s1", type: "object", properties: { city: { type: "string" } } })
      source = Featurevisor::Schemas::OptionSource.new(key: "cities", path: "city", lookup: ->(_value, _info) { raise "down" })
      result = schemas.get("signUp", option_sources: [source]).validate({ "city" => "Utrecht" })
      expect(result.issues.map(&:code)).to eq(["refineError"])
      expect(diagnostics.map { |diagnostic| [diagnostic[:code], diagnostic[:details]] })
        .to eq([["schema_check_error", { schemaKey: "signUp", check: "cities", path: "city" }]])
    end
  end

  describe "a view" do
    let(:content) do
      { signUp: { hash: "s1", type: "object", properties: { taxId: { type: "string" } }, required: [],
                  mutations: [{ key: "dutch", conditions: [{ attribute: "country", operator: "equals", value: "nl" }],
                                operations: [{ op: "appendUnique", path: ["required"], value: "taxId" }] }] } }
    end

    it "follows the context and the sticky values its mutations read" do
      f, schemas = build(content)
      field = schemas.get("signUp").with_input({}).field("taxId")
      expect(field.constraints.required).to be(false)
      f.set_context({ country: "nl" })
      expect(field.constraints.required).to be(true)
      f.set_context({ country: "de" })
      expect(field.constraints.required).to be(false)
      f.set_context({ country: "nl" })
      expect(field.constraints.required).to be(true)
    end

    it "keeps what it derives while nothing changes" do
      _f, schemas = build(content)
      field = schemas.get("signUp").with_input({}).field("taxId")
      expect(field.constraints).to equal(field.constraints)
    end
  end

  describe "Values.number_text" do
    # Each checked against node -e 'console.log(String(x))'.
    {
      1e23 => "1e+23", 1e-7 => "1e-7", 0.00001 => "0.00001", 1e-6 => "0.000001", 1e21 => "1e+21", 1e20 => "100000000000000000000",
      123456789012345680000.0 => "123456789012345680000", 0.1 => "0.1", -0.5 => "-0.5", 100.0 => "100", 1.5e-10 => "1.5e-10",
      -1e-7 => "-1e-7", 123.456 => "123.456", 1e300 => "1e+300", 5e-324 => "5e-324",
      1.7976931348623157e308 => "1.7976931348623157e+308", 0.000001234 => "0.000001234", 1234567.891 => "1234567.891",
      9007199254740993.0 => "9007199254740992", 12345678901234567890.0 => "12345678901234567000", 0.30000000000000004 => "0.30000000000000004",
      -2.0 => "-2", 0.0 => "0", 1.0e-5 => "0.00001"
    }.each do |number, text|
      it "writes #{number.inspect} as #{text}" do
        expect(Featurevisor::Schemas.const_get(:Values).number_text(number)).to eq(text)
      end
    end

    it "words a message with them" do
      _f, schemas = build(small: { hash: "s1", type: "number", minimum: 0.00001 }, big: { hash: "b1", type: "number", maximum: 1e23 })
      expect(schemas.validate("small", 0.000001).issues.first.message).to eq("Value must be at least 0.00001 (got 0.000001).")
      expect(schemas.validate("big", 1e24).issues.first.message).to eq("Value must be at most 1e+23 (got 1e+24).")
    end
  end

  describe "a pattern with a dash that is no range" do
    it "compiles without a warning, meaning the same" do
      patterns = Featurevisor::Schemas.const_get(:Patterns)
      warnings = StringIO.new
      original = $stderr
      $stderr = warnings
      begin
        regexes = ["^[a-c-e]$", "^[-a]$", "^[a-]$", "^[+-]$"].map { |source| patterns.compile(source) }
        verbose = $VERBOSE
        $VERBOSE = true
        regexes << patterns.compile("^[x-z-9]$")
        $VERBOSE = verbose
      ensure
        $stderr = original
      end
      expect(warnings.string).to eq("")
      expect(regexes.all?).to be(true)
      matches = ->(regex, text) { patterns.match?(regex, text) }
      expect(%w[a b c d e -].map { |text| matches.call(regexes[0], text) }).to eq([true, true, true, false, true, true])
      expect(%w[a b - +].map { |text| matches.call(regexes[1], text) }).to eq([true, false, true, false])
      expect(%w[a b -].map { |text| matches.call(regexes[2], text) }).to eq([true, false, true])
      expect(%w[+ , -].map { |text| matches.call(regexes[3], text) }).to eq([true, false, true])
      expect(%w[x y z - 9 8].map { |text| matches.call(regexes[4], text) }).to eq([true, true, true, true, true, false])
    end
  end
end
