require "featurevisor-schemas"
require "json"
require "uri"

# What the fixtures cannot say, because it is the Ruby API's own: the shapes a value and form data can arrive in,
# what a result holds, the order of issues, bounds on hostile schemas and values, and many threads at once.
RSpec.describe "Featurevisor::Schemas for forms" do
  def schemas_for(map, context: {}, variables: {})
    datafile = { schemaVersion: "4", revision: "1", segments: {}, features: {}, variables: variables, schemas: map }
    Featurevisor::Schemas.create(Featurevisor.create_featurevisor(datafile: JSON.generate(datafile), context: context, log_level: "fatal"))
  end

  let(:profile) do
    { profile: { hash: "p1", type: "object", required: %w[name email],
                 properties: { name: { type: "string", trim: true, blank: "absent", annotations: { title: "Name", default: "Ada" } },
                               email: { type: "string", blank: "absent", format: "semver" },
                               age: { type: "integer", minimum: 18, exclusiveMaximum: 100, multipleOf: 2 },
                               born: { type: "string", format: "date" },
                               newsletter: { type: "boolean", annotations: { default: true } },
                               secret: { type: "string", excluded: true },
                               tags: { type: "array", items: { type: "string" } } } } }
  end

  describe "what validating answers with" do
    let(:schemas) { schemas_for(profile) }
    ProfileRequest = Struct.new(:name, :email)

    it "is the value as given when the rules read it as it is, a struct included" do
      request = ProfileRequest.new("Ada", "1.2.3")
      result = schemas.validate("profile", request)
      expect(result.valid?).to be(true)
      expect(result.value).to equal(request)
      given = { name: "Ada", email: "1.0.0" }
      expect(schemas.parse("profile", given)).to equal(given)
    end

    it "is the value as read when the rules changed it, and the value given never changes" do
      given = { "name" => "  Ada  ", "email" => "1.2.3", "secret" => "x", "age" => 20 }
      result = schemas.validate("profile", given)
      expect(result.issues).to eq([])
      expect(result.value).to eq({ "name" => "Ada", "email" => "1.2.3", "age" => 20 })
      expect(given).to eq({ "name" => "  Ada  ", "email" => "1.2.3", "secret" => "x", "age" => 20 })
      expect(schemas.parse("profile", given)).to eq(result.value)
    end

    it "is the value given when there are issues, and a blank field counts as missing" do
      given = { "name" => "   ", "email" => "" }
      result = schemas.validate("profile", given)
      expect(result.issues.map { |issue| [issue.code, issue.path] }).to contain_exactly(["required", ["name"]], ["required", ["email"]])
      expect(result.value).to equal(given)
    end

    it "words an issue of a titled field in the form's words" do
      result = schemas.validate("profile", { "email" => "1.2.3" })
      expect(result.issues.map(&:message)).to eq(["Name is required."])
    end

    it "judges exclusive limits, multiples and dates" do
      result = schemas.validate("profile", { "name" => "Ada", "email" => "1.2.3", "age" => 101, "born" => "2026-02-30" })
      expect(result.issues.map(&:code)).to contain_exactly("exclusiveMaximum", "multipleOf", "format")
      expect(schemas.get("profile").field("born").render_as).to eq("date")
    end
  end

  describe "starting a form" do
    let(:schemas) { schemas_for(profile) }
    let(:handle) { schemas.get("profile") }

    it "takes no record, and a record saved as null, as the defaults" do
      expect(handle.starting_values).to eq({ "name" => "Ada", "newsletter" => true })
      expect(handle.starting_values(nil)).to eq({ "name" => "Ada", "newsletter" => true })
    end

    it "puts a saved record over the defaults, leaves out keys the schema lacks, and never takes a default for a cleared field" do
      saved = { "id" => 7, "email" => "1.0.0", "name" => nil }
      expect(handle.starting_values(saved)).to eq({ "email" => "1.0.0", "newsletter" => true })
      expect(saved).to eq({ "id" => 7, "email" => "1.0.0", "name" => nil })
    end

    it "starts a schema that comes back to itself one level deep, and a deep record no deeper than validating goes" do
      tree = schemas_for({ tree: { hash: "t1", type: "object",
                                   properties: { label: { type: "string", annotations: { default: "node" } },
                                                 children: { type: "array", items: { schema: "tree" } } } } })
      expect(tree.get("tree").starting_values).to eq({ "label" => "node" })
      deep = {}
      cursor = deep
      1000.times { cursor["children"] = [{}]; cursor = cursor["children"][0] }
      expect { tree.get("tree").starting_values(deep) }.not_to raise_error
    end

    it "reads defaults under the mutations that match the context" do
      form = schemas_for({ order: { hash: "o1", type: "object",
                                    properties: { currency: { type: "string", annotations: { default: "EUR" } } },
                                    mutations: [{ key: "uk", conditions: [{ attribute: "country", operator: "equals", value: "gb" }],
                                                  operations: [{ op: "set", path: %w[properties currency annotations default], value: "GBP" }] }] } })
      expect(form.get("order").starting_values).to eq({ "currency" => "EUR" })
      expect(form.get("order").starting_values(nil, context: { country: "gb" })).to eq({ "currency" => "GBP" })
    end
  end

  describe "reading form data" do
    let(:handle) { schemas_for(profile).get("profile") }

    it "takes a hash of names to lists of texts, as CGI.parse gives" do
      data = { "name" => [" Ada "], "age" => ["20"], "newsletter" => ["on"], "tags" => %w[a b], "ignored" => ["x"] }
      expect(handle.from_form_data(data)).to eq({ "name" => " Ada ", "age" => 20, "newsletter" => true, "tags" => %w[a b] })
    end

    it "takes a list of name and text pairs, as URI.decode_www_form gives, in the order a browser posted them" do
      pairs = URI.decode_www_form("tags=a&name=Ada&tags=b&age=&newsletter=false")
      expect(handle.from_form_data(pairs)).to eq({ "tags" => %w[a b], "name" => "Ada", "newsletter" => false })
    end

    it "leaves a number a double cannot hold as the text it was" do
      expect(handle.from_form_data([%w[age 12345678901234567890]])["age"]).to eq("12345678901234567890")
      expect(handle.from_form_data([%w[age 1e3]])["age"]).to eq("1e3")
      expect(handle.from_form_data([%w[age 55.000]])["age"]).to eq("55.000")
      expect(handle.from_form_data([%w[age 1.5]])["age"]).to eq("1.5")
    end

    it "reads a list's rows in index order, numbered from 0, with no cap on an index" do
      expect(handle.from_form_data([["tags[5]", "a"]])).to eq({ "tags" => ["a"], "newsletter" => false })
      expect(handle.from_form_data([["tags[900000000]", "a"], ["tags[2]", "b"]])).to eq({ "tags" => %w[b a], "newsletter" => false })
      expect(handle.from_form_data([["tags[0]", "a"], ["tags[1]", "b"]])).to eq({ "tags" => %w[a b], "newsletter" => false })
    end
  end

  describe "ordering issues" do
    let(:schemas) { schemas_for(profile) }

    it "puts them in the order of the form, with the whole value first and keys the schema lacks last" do
      form = schemas.get("profile")
      issues = schemas.validate("profile", { "zzz" => 1, "age" => 1, "tags" => ["a", 2, 3] }).issues
      ordered = Featurevisor::Schemas.order_issues(issues, form).map { |issue| [issue.code, issue.path] }
      # Fields come in name order here, since the schema has no order of its own.
      expect(ordered.first).to eq(["minimum", ["age"]])
      expect(ordered.last).to eq(["additionalProperties", ["zzz"]])
      expect(ordered.index(["required", ["name"]])).to be < ordered.index(["type", ["tags", 1]])
      expect(ordered.index(["type", ["tags", 1]])).to be < ordered.index(["type", ["tags", 2]])
    end

    it "keeps issues at one place in the order they came, and accepts findings of a server's own" do
      ServerFinding = Struct.new(:path, :message)
      findings = [ServerFinding.new(["tags"], "1"), ServerFinding.new([], "whole"), ServerFinding.new(["tags"], "2"), ServerFinding.new(["age"], "first")]
      ordered = Featurevisor::Schemas.order_issues(findings, schemas.get("profile"))
      expect(ordered.map(&:message)).to eq(%w[whole first 1 2])
    end
  end

  describe "describing a view" do
    let(:schemas) { schemas_for(profile) }

    it "says what does not apply, what is left, and what to validate again" do
      view = schemas.get("profile").with_input({ "name" => " Ada ", "secret" => "x", "email" => "" })
      expect(view.payload).to eq({ "name" => "Ada" })
      expect(view.field("secret").excluded?).to be(true)
      expect(view.field("name").excluded?).to be(false)
      expect(view.progress.required).to eq(%w[name email])
      expect(view.progress.missing).to eq(%w[email])
      expect(schemas.get("profile").payload).to be_nil
    end

    it "gives the hash of the schema, and a version that changes with a datafile" do
      handle = schemas.get("profile")
      expect(handle.schema_hash).to eq("p1")
      expect(handle.version).to be_a(String)
      expect(schemas.get("missing").schema_hash).to be_nil
    end

    it "follows the context in the version of a schema whose rules read it" do
      form = schemas_for({ limited: { hash: "l1", type: "object", properties: { n: { type: "integer", maximum: { attribute: "limit" } } } } },
                         context: { limit: 5 })
      handle = form.get("limited")
      before = handle.version
      form.send(:store).f.set_context({ limit: 6 })
      expect(handle.version).not_to eq(before)
    end

    it "limits the constraints of an integer by exclusive limits and multiples" do
      form = schemas_for({ count: { hash: "c1", type: "integer", exclusiveMinimum: 0, exclusiveMaximum: 10, multipleOf: 2 } })
      constraints = form.get("count").constraints
      expect([constraints.min, constraints.max, constraints.step]).to eq([2, 8, 2])
    end
  end

  describe "bounds" do
    it "stops a value that nests through references, and a schema that is a branch of itself" do
      form = schemas_for({ tree: { hash: "t1", type: "object", properties: { children: { type: "array", items: { schema: "tree" } } } },
                          loop: { hash: "l1", oneOf: [{ schema: "loop" }, { type: "string" }] },
                          maybe: { hash: "m1", oneOf: [{ schema: "maybe" }, { const: nil }] } })
      deep = {}
      cursor = deep
      5000.times { cursor["children"] = [{}]; cursor = cursor["children"][0] }
      expect(form.validate("tree", deep).issues.map(&:code)).to eq(["refineError"])
      expect { form.validate("loop", "x") }.not_to raise_error
      expect { form.get("maybe").field("a.b").validate(1) }.not_to raise_error
      expect { form.get("maybe").with_input(nil).progress }.not_to raise_error
    end

    it "compares two lists a thousand levels deep in one pass, and does not run out of stack for deeper ones" do
      form = schemas_for({ list: { hash: "u1", type: "array", uniqueItems: true, items: { type: "array" } } })
      nested = lambda do |levels|
        value = []
        levels.times { value = [value] }
        value
      end
      expect(form.validate("list", [nested.call(5000), nested.call(5001)]).issues.map(&:code)).to include("uniqueItems")
      expect(form.validate("list", (1..2000).map { |index| [index.to_s] }).issues).to eq([])
    end

    it "reads form data through a name as long as a tree is deep" do
      form = schemas_for({ tree: { hash: "t1", type: "object", properties: { label: { type: "string" }, children: { type: "array", items: { schema: "tree" } } } } })
      name = ("children[0]." * 20_000) + "label"
      expect { form.get("tree").from_form_data([[name, "x"]]) }.not_to raise_error
    end
  end

  describe "text and numbers from outside" do
    let(:schemas) do
      schemas_for({ t: { hash: "t", type: "object", properties: { name: { type: "string", trim: true, blank: "absent", pattern: "^a+$", maxLength: 5 },
                                                                    kind: { type: "string", enum: %w[a b] }, n: { type: "integer", maximum: 5 },
                                                                    list: { type: "array", uniqueItems: true, items: { type: "number" } } } } })
    end

    it "never raises for invalid bytes or another encoding, counts each invalid byte as one character and matches no pattern" do
      invalid = "a\xE2\x82".dup.force_encoding("UTF-8")
      expect { schemas.validate("t", { "name" => invalid, "kind" => invalid }) }.not_to raise_error
      codes = schemas.validate("t", { "name" => invalid }).issues.map(&:code)
      expect(codes).to eq(["pattern"])
      binary = "\xFF\xFF\xFF\xFF\xFF\xFF".b
      expect(schemas.validate("t", { "name" => binary }).issues.map(&:code)).to contain_exactly("pattern", "maxLength")
      latin = "  aaa ".encode("ISO-8859-1")
      expect(schemas.validate("t", { "name" => latin }).issues).to eq([])
      expect(schemas.get("t").from_form_data([["name".b, "\xFF".b], ["bad\xFF", "x"]])).to be_a(Hash)
      expect { schemas.validate("t", { "bad\xFF".b => 1 }) }.not_to raise_error
    end

    it "reads an integer beyond a double as a number that is not finite, and two a double cannot tell apart as the same" do
      expect(schemas.validate("t", { "n" => 10**400 }).issues.map { |issue| [issue.code, issue.params[:received]] }).to eq([["type", "Infinity"]])
      expect(schemas.validate("t", { "list" => [9_007_199_254_740_992, 9_007_199_254_740_993] }).issues.map(&:code)).to eq(["uniqueItems"])
    end

    it "does not let two keys that read as the same text collide" do
      expect { schemas.validate("t", { :kind => "a", "kind" => "b" }) }.to raise_error(ArgumentError, /same text/)
    end
  end

  describe "what a request names" do
    it "reads a form name of at most 256 steps, and keeps the place of a row in one pass" do
      form = schemas_for({ tree: { hash: "t1", type: "object", properties: { rows: { type: "array", items: { type: "object", properties: { a: { type: "string" } } } } } } })
      long = "rows" + ("[0]" * 60_000)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(form.get("tree").from_form_data([[long, ""], ["rows[0].a", ""]])).to eq({ "rows" => [{}] })
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
    end

    it "keeps at most a thousand field handles, and starts again" do
      handle = schemas_for({ o: { hash: "o", type: "object", additionalProperties: { type: "string" } } }).get("o")
      2500.times { |index| handle.field("k#{index}") }
      expect(handle.instance_variable_get(:@handles).size).to be <= 1024
    end

    it "remembers at most a thousand reports, and tells again past them" do
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(schemaVersion: "4", revision: "1", segments: {}, features: {}, variables: {}, schemas: {}), log_level: "warn",
                                           on_diagnostic: ->(_diagnostic) {})
      form = Featurevisor::Schemas.create(f)
      2500.times { |index| form.validate("missing#{index}", {}) }
      expect(form.send(:store).instance_variable_get(:@reported).size).to be <= 1024
    end

    it "starts a list of ten thousand rows in a second or two" do
      form = schemas_for({ l: { hash: "l", type: "object", properties: { rows: { type: "array", items: { type: "object", properties: { id: { type: "integer" }, name: { type: "string", annotations: { default: "x" } } } } } } } })
      rows = (1..10_000).map { |index| { "id" => index } }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(form.get("l").starting_values({ "rows" => rows })["rows"].last).to eq({ "id" => 10_000, "name" => "x" })
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
    end

    it "fails branches that each lead back at once" do
      branches = (1..40).map { { schema: "loop" } }
      form = schemas_for({ loop: { hash: "l", oneOf: branches + [{ type: "string" }] } })
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(form.validate("loop", 1).issues).not_to be_empty
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
    end
  end

  it "reads choices written as constants and nullable lists by their kind, and ends on a schema that comes back to itself" do
    schemas = schemas_for({
      form: { hash: "f1", type: "object", properties: {
        level: { oneOf: [{ const: 1 }, { const: 2 }] },
        size: { oneOf: [{ enum: [1, 2] }, { const: nil }] },
        extras: { oneOf: [{ type: "array", items: { type: "string", enum: %w[a b] } }, { const: nil }] },
        loop: { schema: "loop" }
      } },
      loop: { hash: "l1", oneOf: [{ schema: "loop" }, { const: nil }] }
    })
    value = schemas.get("form").from_form_data("level=2&size=1&extras=a&extras=b&loop=1")
    expect(JSON.parse(JSON.generate(value))).to eq("level" => 2, "size" => 1, "extras" => %w[a b], "loop" => "1")
  end

  it "validates, describes and reads form data from many threads at once" do
    schemas = schemas_for(profile)
    handle = schemas.get("profile")
    threads = Array.new(8) do |number|
      Thread.new do
        50.times do
          view = handle.with_input({ "name" => " Ada #{number} ", "email" => "1.0.0" })
          raise "payload" unless view.payload["name"] == "Ada #{number}"
          raise "issues" unless schemas.validate("profile", { "name" => "Ada", "email" => "1.0.0" }).valid?
          raise "form" unless handle.from_form_data([["age", "20"]]) == { "age" => 20, "newsletter" => false }
          raise "progress" unless view.progress.missing.empty?
          raise "start" unless handle.starting_values["name"] == "Ada"
        end
      end
    end
    expect { threads.each(&:join) }.not_to raise_error
  end
end
