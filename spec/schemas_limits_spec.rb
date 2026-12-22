# frozen_string_literal: true

require "json"
require "featurevisor-schemas"

# What a request can make a validation do, what the fields of a view share, and what a listener registered
# before the schemas instance reads.
RSpec.describe "Featurevisor::Schemas limits" do
  LIMITS = JSON.parse(File.read(File.expand_path("../conformance/schemas-datafile.json", __dir__), encoding: Encoding::UTF_8))["limits"]

  # A feature nobody has, unless a sticky value gives it.
  BETA = { key: "beta", bucketBy: "userId",
           traffic: [{ key: "all", segments: "*", percentage: 0, allocation: [] }] }.freeze

  TREE = { hash: "t", type: "object",
           properties: { name: { type: "string" }, children: { type: "array", items: { schema: "tree" } } } }.freeze

  RULE = { hash: "r", oneOf: [
    { type: "object", properties: { not: { schema: "rule" }, a: { type: "string" } } },
    { type: "object", properties: { not: { schema: "rule" }, b: { type: "string", trim: true } }, required: ["b"] }
  ] }.freeze

  def datafile(schemas, revision = "1")
    JSON.generate(schemaVersion: "4", revision: revision, segments: {}, features: { beta: BETA }, variables: {},
                  schemas: schemas)
  end

  def instance(schemas, **options)
    Featurevisor.create_featurevisor(datafile: datafile(schemas), log_level: "fatal", **options)
  end

  def schemas_of(schemas, **options)
    Featurevisor::Schemas.create(instance(schemas, **options))
  end

  def fixture
    Featurevisor::Schemas.create(Featurevisor.create_featurevisor(datafile: JSON.generate(LIMITS["datafile"]), log_level: "fatal"))
  end

  def nest(value, under, levels)
    levels.times { value = { under => value } }
    value
  end

  def nest_beside(value, levels)
    levels.times { value = { "not" => value, "a" => "x" } }
    value
  end

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def shown(issues, expected)
    issues.map { |issue| JSON.parse(JSON.generate(issue.to_h.compact)).slice(*expected.flat_map(&:keys).uniq) }
  end

  describe "the shared fixture" do
    it "judges values nested as deep as its cases say" do
      LIMITS["values"].each do |entry|
        value = nest(entry["value"], entry["under"], entry["levels"])
        issues = fixture.validate(entry["schema"], value).issues
        expect(shown(issues, entry["issues"])).to eq(entry["issues"])
      end
    end

    it "reads form names as deep as its cases say" do
      LIMITS["names"].each do |entry|
        value = fixture.get(entry["schema"]).from_form_data([[entry["repeat"] * entry["times"] + entry["last"], "x"]])
        depth = 0
        while value.is_a?(Hash) && value.key?(entry["under"])
          depth += 1
          value = value[entry["under"]]
        end
        expect(depth).to eq(entry["depth"])
      end
    end

    it "judges fields at paths as long as its cases say" do
      LIMITS["fields"].each do |entry|
        path = entry["repeat"] * entry["times"] + entry["last"]
        view = fixture.get(entry["schema"]).with_input(entry["input"])
        issues = view.field(path).validate(entry["value"]).issues
        expect(shown(issues, entry["issues"])).to eq(entry["issues"])
        expect(view.dependents(path)).to eq(entry["dependents"]) if entry.key?("dependents")
      end
    end
  end

  describe "what a request can make a validation do" do
    it "tries each value once in branches that lead to the same schema" do
      # Without that, forty levels would take 2 to the 40th tries.
      s = schemas_of({ rule: RULE })
      expect(s.valid?("rule", nest_beside({ "a" => "x" }, 40))).to be(true)
      expect(s.validate("rule", nest_beside({ "b" => " y " }, 40)).value).to eq(nest_beside({ "b" => "y" }, 40))
      issues = s.validate("rule", nest_beside({ "c" => 1 }, 40)).issues
      expect(issues.map { |issue| [issue.path, issue.code, issue.params] }).to eq([[[], "oneOf", { matches: 0 }]])
    end

    it "reads what is beside a value wherever a branch is tried again" do
      shared = %w[a b]
      limit = { lookup: { table: { small: 1, large: 2 } }, key: { input: "size" } }
      s = schemas_of({ rows: { hash: "r", type: "array", items: { type: "object", properties: {
        size: { type: "string" },
        tags: { oneOf: [{ type: "array", items: { type: "string" }, maxItems: limit },
                        { type: "array", items: { type: "string" }, minItems: 9 }] }
      } } } })
      issues = s.validate("rows", [{ "size" => "large", "tags" => shared }, { "size" => "small", "tags" => shared }]).issues
      expect(issues.map(&:path)).to eq([[1, "tags"]])
    end

    it "keeps nothing a branch said for the next validation" do
      table = { lookup: { table: { small: 1, large: 2 } }, key: { attribute: "size" } }
      s = schemas_of({ tags: { hash: "r", oneOf: [{ type: "array", items: { type: "string" }, maxItems: table },
                                                { type: "array", items: { type: "string" }, minItems: 9 }] } })
      value = %w[a b]
      expect(s.valid?("tags", value, context: { size: "large" })).to be(true)
      expect(s.valid?("tags", value, context: { size: "small" })).to be(false)
      value << "c"
      expect(s.valid?("tags", value, context: { size: "large" })).to be(false)
    end

    it "looks at each issue once for a check beside many failing rows" do
      s = schemas_of({ team: { hash: "t", type: "object", properties: {
        rows: { type: "array", items: { type: "object", properties: { email: { type: "string", minLength: 3 } } } }
      } } })
      asked = 0
      check = Featurevisor::Schemas::Refinement.new(key: "free", path: "rows[].email", check: ->(_email, _info) { asked += 1; true })
      team = s.get("team", refine: [check])
      rows = Array.new(20_000) { |at| { "email" => at.odd? ? "user" : "x" } }
      issues = nil
      # Comparing each row with every issue takes minutes.
      expect(elapsed { issues = team.validate({ "rows" => rows }).issues }).to be < 20
      expect([issues.length, asked]).to eq([10_000, 10_000])
    end

    it "keeps a bounded number of combinations of a node's mutations" do
      names = Array.new(10) { |at| "f#{at}" }
      form = { hash: "f", type: "object", required: [],
               properties: names.flat_map { |name| [[name, { type: "boolean" }], ["#{name}Why", { type: "string" }]] }.to_h,
               mutations: names.map do |name|
                 { key: name, conditions: { input: name, operator: "equals", value: true },
                   operations: [{ op: "append", path: ["required"], value: "#{name}Why" }] }
               end }
      s = schemas_of({ form: form })
      engine = Featurevisor::Schemas.const_get(:Engine)
      booleans = 0
      allow(engine).to receive(:compile_node).and_wrap_original do |original, node, resolver|
        booleans += 1 if node.is_a?(Hash) && node[:type] == "boolean"
        original.call(node, resolver)
      end
      2.times do
        1024.times do |bits|
          on = names.select.with_index { |_name, at| bits[at] == 1 }
          issues = s.validate("form", on.to_h { |name| [name, true] }).issues
          expect(issues.map { |issue| issue.path.first }).to eq(on.map { |name| "#{name}Why" })
        end
      end
      # The fields no mutation changes are not compiled again for another combination.
      expect(booleans).to be < 30
      store = s.instance_variable_get(:@store)
      node = store.entry("form")
      rules = ->(id) { engine.mutated_rules(node, id, store) }
      first = rules.call("0,")
      expect(rules.call("0,")).to equal(first)
      256.times { |bits| rules.call("#{(0..9).select { |at| bits[at] == 1 }.map { |at| "#{at}," }.join}9,") }
      expect(rules.call("0,")).not_to equal(first)
      expect(rules.call("0,")).to eq(first)
    end

    it "reads a form name up to 256 steps deep" do
      tree = schemas_of({ tree: TREE }).get("tree")
      keys = ->(steps) { tree.from_form_data([["#{"children.0." * ((steps - 1) / 2)}name", "leaf"]]).keys }
      expect([keys.call(255), keys.call(257), keys.call(20_001)]).to eq([["children"], [], []])
    end

    it "judges a field alone in a view at a path as long as a request likes" do
      tree = schemas_of({ tree: TREE }).get("tree")
      path = "#{"children.0." * 20_000}name"
      view = tree.with_input({ "name" => "root" })
      expect(view.field(path).validate(1).issues.first.code).to eq("type")
      expect(view.field(path).valid?("leaf")).to be(true)
      expect(view.field(path).with_input("leaf").render_as).to eq("text")
      expect(view.dependents(path)).to eq([])
      expect(tree.dependents(path)).to eq([])
    end

    it "walks a long path of rows once" do
      list = schemas_of({ list: { hash: "l", type: "array", items: { schema: "list" } } }).get("list")
      path = Array.new(8000, "0").join(".")
      # Looking for a list's title from every place on the way takes minutes.
      expect(elapsed { [list, list.with_input([])].each { |handle| handle.field(path).validate([]) } }).to be < 10
    end

    it "keeps a posted number of a million digits as text without working it out" do
      form = schemas_of({ form: { hash: "n", type: "object", properties: { n: { type: "integer" } } } }).get("form")
      values = ["9" * 1_000_000, "-#{"9" * 1_000_000}"]
      expect(elapsed { 5.times { values.each { |text| expect(form.from_form_data([["n", text]])).to eq({ "n" => text }) } } }).to be < 3
      expect(form.from_form_data([["n", "#{"0" * 30}12"]])).to eq({ "n" => 12 })
    end

    # A tree whose every node has a mutation reading the context and one reading the node itself, so conditions
    # are answered at every level, the deepest included.
    def deep_tree(**options)
      schemas_of({ tree: { hash: "t", type: "object",
        properties: { name: { type: "string", trim: true, default: "n" }, children: { type: "array", items: { schema: "tree" } } },
        mutations: [
          { key: "m", conditions: { attribute: "country", operator: "equals", value: "nl" },
            operations: [{ op: "append", path: ["required"], value: "name" }] },
          { key: "i", conditions: { input: "name", operator: "equals", value: "a" },
            operations: [{ op: "set", path: ["properties", "name", "title"], value: "A" }] }
        ] } }, context: { country: "nl" }, **options).get("tree")
    end

    def deep(levels)
      value = { "name" => " x " }
      levels.times { value = { "name" => "a", "children" => [value] } }
      value
    end

    def in_fiber(&block)
      Fiber.new(&block).resume
    end

    it "answers in a fiber as it does on a thread, at every entrance" do
      tree = deep_tree
      value = deep(128)
      name = "#{"children.0." * 128}name"
      view = -> { tree.with_input(value) }
      entrances = {
        validate: -> { r = tree.validate(value); [r.value, r.issues.map(&:to_h)] },
        validate_symbols: -> { tree.validate(value.transform_keys(&:to_sym)).value },
        payload: -> { view.call.payload },
        starting_values: -> { tree.starting_values(value) },
        from_form_data: -> { tree.from_form_data([[name, " y "]]) },
        progress: -> { view.call.progress.to_h },
        field_constraints: -> { view.call.field_constraints.transform_values(&:to_h) },
        constraints: -> { view.call.constraints.to_h },
        fields: -> { view.call.fields.map(&:path) },
        field: -> { tree.field(name).validate("").issues.map(&:to_h) },
        field_of_view: -> { view.call.field(name).validate("").issues.map(&:to_h) },
        dependents: -> { tree.dependents(name) }
      }
      entrances.each do |entrance, ask|
        outside = ask.call
        # The description of a handle is kept, so each side asks a handle of its own.
        tree = deep_tree
        inside = in_fiber { ask.call }
        expect(inside == outside).to be(true), "#{entrance} differs in a fiber"
      end
    end

    # A schema whose module notes what it can read of its caller, and on which thread.
    def noting(seen)
      f = instance({ tree: TREE })
      f.add_module(name: "user", before_evaluation: lambda do |options|
        seen << [Thread.current, Thread.current[:user_id], Thread.current.thread_variable_get(:tenant)]
        options
      end)
      Featurevisor::Schemas.create(f).get("tree")
    end

    def as_caller
      Thread.current[:user_id] = "user-1"
      Thread.current.thread_variable_set(:tenant, "tenant-1")
      yield
    end

    it "walks a deep value on the thread it is asked on, outside a fiber" do
      seen = []
      tree = noting(seen)
      [33, 128].each do |levels|
        Thread.new do
          as_caller do
            tree.validate(deep(levels))
            view = tree.with_input(deep(levels))
            view.payload
            view.progress
            tree.starting_values(deep(levels))
            expect(seen.map(&:first).uniq).to eq([Thread.current]), "#{levels} levels"
          end
        end.join
        seen.clear
      end
    end

    it "walks a deep value in a fiber under what its caller keeps, and reports one evaluation" do
      seen = []
      tree = noting(seen)
      Thread.new do
        as_caller do
          result = in_fiber do
            Thread.current[:user_id] = "user-2"
            tree.validate(deep(128))
          end
          expect(result.issues).to eq([])
        end
        expect(seen.map { |_, user, tenant| [user, tenant] }).to eq([["user-2", "tenant-1"]])
        expect(seen.first.first).not_to equal(Thread.current)
      end.join
    end

    it "shares the Rails execution state of its caller, however the installed release takes it" do
      context = Struct.new(:state)
      # Until Rails 8.0 the state is shared for good and a block ignored, and from 8.1 while the block runs.
      [->(shared, other, &_block) { shared.state = other }, ->(shared, other, &block) { shared.state = other; block.call }].each do |share|
        shared = context.new
        rails = Module.new
        rails.define_singleton_method(:isolation_level) { :fiber }
        rails.define_singleton_method(:share_with) { |other, &block| share.call(shared, other, &block) }
        stub_const("ActiveSupport::IsolatedExecutionState", rails)
        ran = 0
        caller, answer = in_fiber { [Fiber.current, Featurevisor::Schemas.const_get(:Values).on_full_stack { ran += 1 }] }
        expect([shared.state, answer, ran]).to eq([caller, 1, 1])
      end
    end

    it "fails closed past what a thread holds too" do
      tree = deep_tree
      [-> { tree.validate(deep(1000)) }, -> { in_fiber { tree.validate(deep(1000)) } }].each do |ask|
        expect(ask.call.issues.map(&:code).uniq).to eq(["refineError"])
      end
      expect { in_fiber { [tree.with_input(deep(1000)).payload, tree.starting_values(deep(1000))] } }.not_to raise_error
    end
  end

  it "reads a referenced schema that changed while the datafile kept its revision" do
    merged = JSON.parse(File.read(File.expand_path("../conformance/schemas-datafile.json", __dir__), encoding: Encoding::UTF_8))["keptRevisionMerged"]
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(merged["first"]), log_level: "fatal")
    heard = nil
    f.on("datafile_set", ->(_details) { heard&.call })
    handle = Featurevisor::Schemas.create(f).get(merged["schema"])
    check = lambda do |expected|
      # Each constraint the field has, under the name the fixture gives it.
      found = handle.field_constraints.transform_values do |each|
        each.to_h.reject { |_, held| held.nil? || held == false }.transform_keys { |key| key.to_s.gsub(/_(\w)/) { Regexp.last_match(1).upcase } }
      end
      expect(found).to eq(expected["constraints"])
      merged["values"].zip(expected["results"]).each do |value, result|
        found = handle.validate(value)
        expect(JSON.parse(JSON.generate(found.issues))).to eq(result["issues"])
        expect(JSON.parse(JSON.generate(found.value))).to eq(result["value"]) if result["issues"].empty?
      end
    end

    check.call(merged["before"])
    # A listener registered before the schemas instance reads what a later call does.
    checked = false
    heard = lambda do
      check.call(merged["after"])
      checked = true
    end
    f.set_datafile(JSON.generate(merged["merge"]))
    expect(checked).to be(true)
    check.call(merged["after"])
  end

  it "takes another kind of value for a branch once a schema inside it changes" do
    pair = { oneOf: [
      { type: "object", properties: { in: { schema: "inner" }, a: { type: "string" } }, required: ["in", "a"] },
      { type: "object", properties: { in: { const: "x" }, b: { type: "string" } }, required: ["in"] }
    ] }
    f = instance({ outer: { hash: "o", oneOf: [pair, { type: "string" }] }, inner: { hash: "s", type: "string" } })
    s = Featurevisor::Schemas.create(f)
    # No constant tells the two apart yet, so the pair cannot say what it takes.
    expect(s.validate("outer", { "in" => "p" }).issues.map(&:code)).to eq(["oneOf"])
    f.set_datafile(datafile({ inner: { hash: "p", const: "p" } }))
    expect(s.validate("outer", { "in" => "p" }).issues.map { |issue| [issue.code, issue.path] }).to eq([["required", ["a"]]])
  end

  it "encodes an issue of a name a request gives that is no UTF-8" do
    name = "a\xFF".dup.force_encoding("UTF-8")
    s = schemas_of({ m: { hash: "m", type: "object", additionalProperties: { type: "string", maxLength: 1 } } })
    [name, name.b].each do |given|
      issues = s.get("m").field(given).validate("long").issues
      expect(issues.map { |issue| issue.params[:key] }).to eq(["a\uFFFF"])
      expect { JSON.generate(issues.map(&:to_h)) }.not_to raise_error
      expect { s.get("m").dependents(given) }.not_to raise_error
    end
  end

  describe "what the fields of a view share" do
    let(:names) { Array.new(100) { |at| "f#{at}" } }

    def form(**entry)
      { form: { hash: "f", type: "object",
                properties: Array.new(100) { |at| ["f#{at}", { type: "string" }] }.to_h.merge("code" => { type: "string", excluded: true }),
                issues: [{ key: "same", path: "f1", message: "Not the same", **entry }] } }
    end

    it "reads the view's own values once for all of them" do
      s = schemas_of(form(conditions: { input: "f0", operator: "equals", valueFrom: { input: "f1" } }))
      view = s.get("form").with_input(names.to_h { |name| [name, "x"] }.merge("code" => "secret"))
      reads = 0
      allow_any_instance_of(view.class).to receive(:read_view).and_wrap_original do |original, *arguments|
        reads += 1
        original.call(*arguments)
      end
      expect(names.reject { |name| view.field(name).valid?("x") }).to eq(["f1"])
      expect(reads).to eq(1)
      # A field with a value of its own is judged among the others as they are, and the view stays.
      expect([view.field("f1").valid?("y"), view.field("f0").valid?("y"), view.field("f1").valid?("x")]).to eq([true, true, false])
    end

    it "does not take nil for an absent field as the view's own value" do
      view = schemas_of(form(conditions: { input: "f0", operator: "exists" })).get("form").with_input({ "f1" => "x" })
      expect([view.field("f1").valid?("x"), view.field("f0").valid?(nil), view.field("f1").valid?("x")]).to eq([true, false, true])
    end

    it "asks for a module's context every time" do
      country = "nl"
      mod = { name: "country", before_evaluation: ->(options) { options.merge(context: options[:context].merge(country: country)) } }
      s = schemas_of(form(conditions: { attribute: "country", operator: "equals", value: "be" }), modules: [mod])
      view = s.get("form").with_input(names.to_h { |name| [name, "x"] })
      [["nl", true], ["be", false], ["nl", true]].each do |now, valid|
        country = now
        expect(view.field("f1").valid?("x")).to eq(valid), now
      end
    end

    it "leaves a field's own object for the caller to change" do
      s = schemas_of({ form: { hash: "f", type: "object", properties: {
        address: { type: "object", properties: { city: { type: "string", trim: true } } }
      } } })
      address = { "city" => " Utrecht " }
      view = s.get("form").with_input({ "address" => address })
      value = view.field("address").validate(address).value
      expect(value).to eq({ "city" => "Utrecht" })
      value["city"] = "changed"
      expect(view.field("address").validate(address).value).to eq({ "city" => "Utrecht" })
      expect(view.field("address.city").validate(" Utrecht ").value).to eq("Utrecht")
    end
  end

  describe "listeners registered before the schemas instance" do
    let(:changing) do
      { hash: "one", type: "object", required: [],
        properties: { vat: { type: "string" }, admin: { type: "boolean" } },
        mutations: [
          { key: "nl", conditions: { attribute: "country", operator: "equals", value: "nl" },
            operations: [{ op: "append", path: ["required"], value: "vat" }] },
          { key: "beta", conditions: { feature: "beta" },
            operations: [{ op: "set", path: %w[properties admin excluded], value: true }] }
        ] }
    end

    def heard_on(event)
      f = instance({ form: changing }, context: { userId: "user-1" })
      heard = []
      say = -> {}
      f.on(event) { |_details| heard << say.call }
      s = Featurevisor::Schemas.create(f)
      handle = s.get("form")
      view = handle.with_input({})
      say = lambda do
        { handle: [handle.field_constraints["vat"].required == true, handle.field("admin").excluded?],
          view: [view.field_constraints["vat"].required == true, view.field("admin").excluded?],
          issues: s.validate("form", { "admin" => 1 }).issues.map(&:code) }
      end
      [f, heard, say.call, handle]
    end

    it "hears of a change of the context after the schemas do" do
      f, heard, before, handle = heard_on("context_set")
      version = handle.version
      expect(before).to eq({ handle: [false, false], view: [false, false], issues: ["type"] })
      f.set_context({ country: "nl" })
      expect(heard).to eq([{ handle: [true, false], view: [true, false], issues: %w[required type] }])
      expect(handle.version).not_to eq(version)
    end

    it "hears of a change of a sticky feature after the schemas do" do
      f, heard, = heard_on("sticky_features_set")
      f.set_sticky_features({ "beta" => { enabled: true } })
      expect(heard).to eq([{ handle: [false, true], view: [false, true], issues: [] }])
    end

    it "hears of a new datafile after the schemas do, with a revision of its own or the same" do
      %w[2 1].each do |revision|
        f, heard, = heard_on("datafile_set")
        following = changing.merge(hash: "two", required: ["vat"], mutations: [])
        f.set_datafile(datafile({ form: following }, revision))
        expect(heard).to eq([{ handle: [true, false], view: [true, false], issues: %w[required type] }])
      end
    end

    it "does not pass a value the new schema refuses" do
      f = instance({ form: { hash: "one", type: "object", properties: { name: { type: "string" } } } })
      heard = []
      say = -> {}
      f.on("datafile_set") { |_details| heard << say.call }
      s = Featurevisor::Schemas.create(f)
      say = -> { s.validate("form", { "name" => "   ", "admin" => true }).issues.map(&:code) }
      expect(s.validate("form", { "name" => "   " }).issues).to eq([])
      following = { hash: "two", type: "object", required: ["name"], properties: {
        name: { type: "string", trim: true, blank: "absent" }, admin: { type: "boolean", excluded: true }
      } }
      f.set_datafile(datafile({ form: following }))
      # The name is blank, so absent and required, and admin no longer applies.
      expect(heard).to eq([["required"]])
    end

    it "counts each change before a listener hears of it" do
      f = instance({})
      api = nil
      f.add_module({ setup: ->(given) { api = given } })
      seen = [api[:get_generation].call]
      grew = lambda do
        seen << api[:get_generation].call
        expect(seen[-1]).to be > seen[-2]
      end
      %w[datafile_set context_set sticky_features_set sticky_variables_set].each { |event| f.on(event) { |_details| grew.call } }
      f.set_datafile(datafile({}))
      f.set_context({ country: "nl" })
      f.set_sticky_features({})
      f.set_sticky_variables({})
      remove = f.add_module({ name: "one" })
      grew.call
      remove.call
      grew.call
      f.add_module({ name: "two" })
      grew.call
      f.remove_module("two")
      grew.call
      expect(seen.length).to eq(9)
    end
  end
end
