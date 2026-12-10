require "featurevisor-schemas"
require "json"

# A schema validation as an evaluation of its own: modules see it through every
# phase, and the result follows what comes back. What schemas-evaluations.json does
# not hold.
RSpec.describe "Featurevisor::Schemas a schema's evaluation" do
  sign_up = {
    hash: "s1", type: "object",
    properties: { email: { type: "string", minLength: 3 }, country: { type: "string" }, state: { type: "string" } },
    required: ["email"],
    messages: { email: { minLength: "At least {minLength} characters" } },
    mutations: [
      { key: "unitedStates", conditions: [{ input: "country", operator: "equals", value: "US" }],
        operations: [{ op: "set", path: ["required"], value: %w[email state] }] },
      { key: "loops", conditions: [{ feature: "loop" }],
        operations: [{ op: "set", path: ["required"], value: %w[email country] }] }
    ]
  }

  define_method(:datafile) do |cyclic: false|
    schema = JSON.parse(JSON.generate(sign_up), symbolize_names: true)
    schema[:mutations].pop unless cyclic
    {
      schemaVersion: "4", revision: "1", segments: {},
      features: { loop: { hash: "f1", bucketBy: "userId",
                          traffic: [{ key: "self", conditions: [{ feature: "loop" }], percentage: 100_000 }] } },
      variables: {}, schemas: { signUp: schema }
    }
  end

  def setup(mod = nil, cyclic: false, translate: nil, log_level: "error")
    diagnostics = []
    f = Featurevisor.create_featurevisor(datafile: datafile(cyclic: cyclic), log_level: log_level, context: { userId: "user-1" },
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
    f.add_module(mod) if mod
    [f, Featurevisor::Schemas.create(f, translate: translate), diagnostics]
  end

  it "is observed with its reason and details, never values or messages" do
    seen = []
    _f, s = setup({ name: "audit", observe_evaluation: ->(evaluation, _options) { seen << evaluation if evaluation[:type] == "schema" } })

    expect(s.get("signUp").validate({ email: "ada@example.com" }).issues).to eq([])
    s.get("signUp").validate({ email: "a", country: "US" })
    s.get("missing").validate({})

    expect(seen).to eq([
                         { type: "schema", key: "signUp", reason: "valid", details: { valid: true, hash: "s1", issues: [] } },
                         { type: "schema", key: "signUp", reason: "invalid",
                           details: { valid: false, hash: "s1", issues: [{ path: ["state"], code: "required", mutation: "unitedStates" },
                                                                         { path: ["email"], code: "minLength" }] } },
                         { type: "schema", key: "missing", reason: "schema_not_found",
                           details: { valid: false, issues: [{ path: [], code: "schemaNotFound" }] } }
                       ])
    expect(seen.inspect).not_to match(/ada@example.com|At least/)
  end

  it "shares one frozen valid answer, so a module cannot change it for later validations" do
    seen = []
    _f, s, diagnostics = setup({ name: "audit", observe_evaluation: ->(evaluation, _options) { seen << evaluation[:details] } })

    2.times { expect(s.validate("signUp", { email: "ada@example.com" }).valid?).to be(true) }

    expect(seen[0]).to equal(seen[1])
    expect(seen[0]).to be_frozen
    expect(seen[0][:issues]).to be_frozen
    expect(seen[0][:hash]).to be_frozen
    expect(diagnostics).to eq([])
  end

  it "fails a validation closed when a module writes into the shared answer, and keeps it for the next" do
    writes = true
    _f, s, diagnostics = setup({ name: "writer", after_evaluation: lambda { |evaluation, _options|
      evaluation[:details][:valid] = false if writes && evaluation[:type] == "schema"
      evaluation
    } })

    expect(s.validate("signUp", { email: "ada@example.com" }).issues.map(&:code)).to eq(["refineError"])
    expect(diagnostics).to eq(["evaluation_error"])
    writes = false
    expect(s.validate("signUp", { email: "ada@example.com" }).valid?).to be(true)
  end

  it "keeps a value valid for a module that copies the evaluation whole" do
    copies = [->(evaluation) { evaluation.dup }, ->(evaluation) { { **evaluation } }, ->(evaluation) { evaluation.merge({}) },
              ->(evaluation) { evaluation.to_h { |key, value| [key, value] } }]
    copies.each do |copy|
      _f, s = setup({ name: "copier", after_evaluation: ->(evaluation, _options) { copy.call(evaluation) } })

      expect(s.validate("signUp", { email: "ada@example.com" }).valid?).to be(true)
      expect(s.validate("signUp", { email: "a" }).issues.map(&:code)).to eq(["minLength"])
    end
  end

  it "lets no observer change the caller's issues, down to their paths" do
    _f, s, diagnostics = setup({ name: "writer", observe_evaluation: lambda { |evaluation, _options|
      evaluation[:details][:issues][0][:path] << "changed" if evaluation[:type] == "schema"
    } })

    result = s.validate("signUp", { email: "a", country: "US" })

    expect(result.issues.map(&:path)).to eq([["state"], ["email"]])
    expect(result.issues.flat_map(&:path)).to all(be_frozen)
    expect(result.issues.map(&:mutation)).to eq(["unitedStates", nil])
    expect(result.issues.first.mutation).to be_frozen
    expect(diagnostics).to eq(["module_observer_error"])

    # A check's issue sits at the check's own path, frozen too.
    check = Featurevisor::Schemas::Refinement.new(key: "never", path: "state", check: ->(_value, _info) { false })
    checked = s.get("signUp", refine: [check]).validate({ email: "ada@example.com", state: "NY" })
    expect(checked.issues.map(&:path)).to eq([["state"]])
    expect(checked.issues.flat_map(&:path)).to all(be_frozen)
  end

  it "shares details frozen through, down to every issue's path, for issues of every kind" do
    seen = []
    df = datafile.merge(schemas: { s: { hash: "abc", type: "object", required: %w[name missing], additionalProperties: false,
                                        properties: { name: { type: "string", minLength: 3 }, tags: { type: "array", items: { type: "string", maxLength: 2 } },
                                                      meta: { type: "object", additionalProperties: { type: "integer" } } } } })
    f = Featurevisor.create_featurevisor(datafile: df, log_level: "fatal")
    f.add_module(name: "audit", observe_evaluation: ->(evaluation, _options) { seen << evaluation })

    Featurevisor::Schemas.create(f).validate("s", { "name" => +"ab", "tags" => [+"abc"], "meta" => { +"k" => "x" }, +"extra" => 1 })

    details = seen.last[:details]
    expect(details[:issues].map { |issue| issue[:code] }).to contain_exactly("required", "minLength", "maxLength", "type", "additionalProperties")
    loose = []
    walk = lambda do |value, path|
      loose << path unless value.frozen?
      case value
      when Hash then value.each { |key, item| walk.call(item, path + [key]) }
      when Array then value.each_with_index { |item, index| walk.call(item, path + [index]) }
      end
    end
    walk.call(details, [])
    expect(loose).to eq([])
    # The evaluation itself is the module's to replace, so it stays a hash it can copy.
    expect(seen.last).not_to be_frozen
  end

  it "keeps the instance's own state when a module builds its own options, so a validation still answers" do
    after = []
    own = lambda do |options|
      { type: options[:type], key: options[:key], feature_key: options[:feature_key], variable_key: options[:variable_key],
        context: options[:context].merge(region: "eu") }.compact
    end
    _f, s, diagnostics = setup({ name: "own", before_evaluation: own, after_evaluation: lambda { |evaluation, _options|
      after << "#{evaluation[:type]} #{evaluation[:reason]}"
      evaluation
    } }, cyclic: false)

    expect(s.validate("signUp", { email: "ada@example.com" }).valid?).to be(true)
    expect(s.validate("signUp", { email: "a", country: "US" }).issues.map(&:code)).to contain_exactly("required", "minLength")

    expect(after).to eq(["schema valid", "schema invalid"])
    expect(diagnostics).to eq([])
  end

  it "is a read, not an answer, when describing a field, so nothing is observed" do
    seen = []
    _f, s = setup({ name: "audit", observe_evaluation: ->(evaluation, _options) { seen << evaluation } })

    expect(s.get("signUp").with_input({ country: "US" }).field("state").constraints.required).to be(true)
    expect(s.get("signUp").field("email").options).to eq([])

    expect(seen).to eq([])
  end

  it "observes a field in a root view with a check once" do
    seen = []
    _f, s = setup({ name: "audit", observe_evaluation: ->(evaluation, _options) { seen << evaluation[:key] if evaluation[:type] == "schema" } })
    check = Featurevisor::Schemas::Refinement.new(key: "same", path: "state", reads: ["country"], check: ->(value, info) { value != info.read("country") })

    result = s.get("signUp", refine: [check]).with_input({ email: "ada@example.com", country: "US" }).field("state").validate("US")

    expect(result.issues.map(&:code)).to eq(["refine"])
    expect(seen).to eq(["signUp"])
  end

  it "answers from what after_evaluation returns: valid drops the issues, invalid with none fails closed" do
    turn = nil
    _f, s = setup({ name: "override", after_evaluation: lambda { |evaluation, _options|
      evaluation[:type] == "schema" && turn ? evaluation.merge(reason: turn) : evaluation
    } })

    turn = "valid"
    expect(s.validate("signUp", { email: "a" }).issues).to eq([])

    turn = "invalid"
    issues = s.validate("signUp", { email: "ada@example.com" }).issues
    expect(issues.map { |issue| [issue.path, issue.code] }).to eq([[[], "refineError"]])
  end

  it "fails a value closed when a mutation's condition fails, such as a dependency cycle, reported once" do
    seen = []
    _f, s, diagnostics = setup({ name: "audit", observe_evaluation: ->(evaluation, _options) { seen << evaluation[:reason] } }, cyclic: true)

    issues = s.validate("signUp", { email: "ada@example.com" }).issues

    expect(issues.map { |issue| [issue.path, issue.code] }).to eq([[[], "refineError"]])
    expect(diagnostics.count("evaluation_error")).to eq(1)
    expect(seen).to eq(["error"])
  end

  it "words the issue of a value failed closed through the application's translator, as every other" do
    _f, s = setup(cyclic: true, log_level: "fatal", translate: ->(issue, _info) { "translated #{issue.code}" })

    issues = s.validate("signUp", { email: "ada@example.com" }).issues

    expect(issues.map { |issue| [issue.path, issue.code, issue.message] }).to eq([[[], "refineError", "translated refineError"]])
  end

  it "words nothing the caller never gets once a condition failed, in a view too" do
    worded = []
    _f, s = setup(cyclic: true, log_level: "fatal", translate: lambda { |issue, _info|
      worded << issue.code
      raise "translator broke" unless issue.code == "refineError"

      nil
    })

    # The field's own issue is not worded once the cycle failed the evaluation, in a view
    # where a mutation's condition is matched while the field is located.
    issues = s.get("signUp").with_input({ country: "NL" }).field("email").validate("a").issues

    expect(issues.map { |issue| [issue.path, issue.code] }).to eq([[[], "refineError"]])
    expect(worded).to eq(["refineError"])
  end

  it "raises an error of the application's own to the caller, once modules saw the evaluation fail" do
    seen = []
    _f, s = setup({ name: "audit", observe_evaluation: ->(evaluation, _options) { seen << evaluation[:reason] } },
                  log_level: "fatal", translate: ->(_issue, _info) { raise "translator broke" })

    # required on email has no message of the schema's own, so the translator words it.
    expect { s.validate("signUp", {}) }.to raise_error(RuntimeError, "translator broke")
    expect(seen).to eq(["error"])
  end

  it "refuses an SDK whose modules have no read, naming the release it needs" do
    older = Object.new
    def older.add_module(mod)
      mod[:setup]&.call({ get_entry: ->(*) {}, get_entry_keys: ->(*) { [] }, evaluate: ->(*) {}, get_revision: -> { "1" } })
      -> {}
    end

    def older.on(*)
      -> {}
    end

    expect { Featurevisor::Schemas.create(older) }.to raise_error(ArgumentError, /answer package evaluations, the release published with it or later/)
  end
end
