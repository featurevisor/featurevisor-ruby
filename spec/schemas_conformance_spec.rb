require "featurevisor-schemas"
require "json"
require "benchmark"

module SchemasSpecHelpers
  # JSON text with keys sorted and numbers by value, so values compare by what they mean.
  def canonical(value)
    case value
    when Hash then "{#{value.map { |key, item| [key.to_s, item] }.sort_by(&:first).map { |key, item| "#{JSON.generate(key)}:#{canonical(item)}" }.join(",")}}"
    when Array then "[#{value.map { |item| canonical(item) }.join(",")}]"
    when Integer, Float then value.to_f.to_s
    when Symbol then JSON.generate(value.to_s)
    else JSON.generate(value)
    end
  end

  def portable(issue, message: false)
    fields = { "code" => issue.code, "path" => issue.path, "params" => issue.params }
    fields["mutation"] = issue.mutation if issue.mutation
    fields.merge!("message" => issue.message, "schema" => issue.schema) if message
    canonical(fields)
  end

  # What a handle's constraints are as the fixtures write them.
  def constraints_of(value)
    { "required" => value.required || nil, "minLength" => value.min_length, "maxLength" => value.max_length,
      "min" => value.min, "max" => value.max, "step" => value.step, "multiple" => value.multiple || nil,
      "minItems" => value.min_items, "maxItems" => value.max_items }.compact
  end

  # A handle's members as the fixtures record them: constraints and options by field for an object, and its own otherwise.
  def members_of(handle)
    object = handle.render_as == "object"
    progress = handle.progress
    { "path" => handle.path, "fieldKeys" => handle.fields.map(&:name),
      "constraints" => object ? handle.field_constraints.transform_values { |value| constraints_of(value) } : constraints_of(handle.constraints),
      "options" => object ? handle.field_options.transform_values { |list| list.map(&:fields) } : handle.options.map(&:fields),
      "renderAs" => handle.render_as, "reads" => handle.reads, "annotations" => handle.annotations, "hash" => handle.schema_hash,
      "excluded" => handle.excluded?, "startingValues" => handle.starting_values, "payload" => handle.payload,
      "dependents" => handle.reads.to_h { |read| [read, handle.dependents(read).sort] },
      "progress" => { "required" => progress.required, "missing" => progress.missing } }
  end
end

# Runs conformance/schemas-validation.json, the cases every schemas package passes.
RSpec.describe "Featurevisor::Schemas validation conformance" do
  include SchemasSpecHelpers

  fixture = JSON.parse(File.read(File.expand_path("../conformance/schemas-validation.json", __dir__), encoding: "UTF-8"), max_nesting: false)

  it "is the version this runner knows" do
    expect(fixture["kind"]).to eq("featurevisor.schemas-validation")
    expect(fixture["schemaVersion"]).to eq(3)
    expect(fixture["cases"]).not_to be_empty
  end

  fixture["cases"].each do |test_case|
    it test_case["name"] do
      datafile = { schemaVersion: "4", revision: "1", segments: test_case["segments"] || {}, features: {},
                   variables: test_case["variables"] || {}, schemas: test_case["schemas"] }
      diagnostics = []
      # Errors reach on_diagnostic only at their own level or below.
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(datafile),
                                           context: (test_case["context"] || {}).transform_keys(&:to_sym), log_level: "error",
                                           on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
      schemas = Featurevisor::Schemas.create(f)
      expected = test_case["issues"].map { |issue| canonical(issue.slice("code", "path", "params", "mutation")) }.sort
      # What validating answers with: the value as the rules read it, which a case can say.
      validated = test_case.fetch("validated") { test_case.fetch("payload") { test_case["value"] } }
      # Twice, so a compiled schema answers as a fresh one does.
      2.times do
        result = schemas.validate(test_case["schema"], test_case["value"])
        expect(result.issues.map { |issue| portable(issue) }.sort).to eq(expected)
        expect(canonical(result.value)).to eq(canonical(validated)) if result.valid?
      end
      if test_case.key?("payload")
        expect(canonical(schemas.get(test_case["schema"]).with_input(test_case["value"]).payload)).to eq(canonical(test_case["payload"]))
      end
      # The error diagnostics the case reports, each once, when it gives them.
      expect(diagnostics.sort).to eq(test_case["diagnostics"].sort) if test_case.key?("diagnostics")
    end
  end
end

# conformance/schemas-datafile.json: a datafile the CLI built, with conditions
# as JSON text, against what the JavaScript package answers for it, messages
# and handle members included.
RSpec.describe "Featurevisor::Schemas on a built datafile" do
  include SchemasSpecHelpers

  expected = JSON.parse(File.read(File.expand_path("../conformance/schemas-datafile.json", __dir__), encoding: "UTF-8"), max_nesting: false)
  datafile = JSON.generate(expected["datafile"])

  it "is the version this runner knows" do
    expect(expected["kind"]).to eq("featurevisor.schemas-datafile")
    expect(expected["schemaVersion"]).to eq(1)
  end

  def schemas_for(datafile, context = {})
    Featurevisor::Schemas.create(Featurevisor.create_featurevisor(datafile: datafile, context: context.transform_keys(&:to_sym), log_level: "fatal"))
  end

  it "validates as JavaScript does" do
    expected["cases"].each do |test_case|
      result = schemas_for(datafile, test_case["context"]).validate(test_case["schema"], test_case["value"])
      actual = result.issues.map { |issue| portable(issue, message: true) }.sort
      wanted = test_case["issues"].map { |issue| canonical(issue) }.sort
      expect(actual).to eq(wanted), "#{test_case["schema"]} #{test_case["value"]}"
    end
  end

  it "tells the same diagnostics as JavaScript does" do
    section = expected["diagnostics"]
    expect(section["cases"]).not_to be_empty
    section["cases"].each do |entry|
      told = []
      hear = lambda do |diagnostic|
        told << canonical(diagnostic.slice(:level, :code, :details)) if diagnostic[:code].to_s.start_with?("schema_")
      end
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(section["first"]), context: section["context"].transform_keys(&:to_sym),
                                           log_level: "debug", on_diagnostic: hear)
      schemas = Featurevisor::Schemas.create(f)
      issues = nil
      validate = lambda do
        told.clear
        issues = schemas.validate(entry["schema"], entry["value"]).issues
        told.sort
      end
      recorded = ->(list) { list.map { |each| canonical(each) }.sort }
      where = entry["schema"]
      expect(validate.call).to eq(recorded.call(entry["first"])), "#{where} first"
      expect(issues.map { |issue| portable(issue, message: true) }.sort).to eq(recorded.call(entry["issues"])), "#{where} issues"
      expect(validate.call).to eq(recorded.call(entry["again"])), "#{where} again"
      f.set_datafile(JSON.generate(section["second"]))
      expect(validate.call).to eq(recorded.call(entry["renewed"])), "#{where} renewed"
    end
  end

  it "names the handle of a field path as JavaScript does" do
    expected["paths"].each do |entry|
      field = schemas_for(datafile).get(entry["schema"]).field(entry["field"])
      expect([field.path, field.name]).to eq([entry["path"], entry["name"]]), entry["field"]
    end
  end

  it "starts a form as JavaScript does" do
    expected["starts"].each_with_index do |start, index|
      saved = start["saved"]
      given = Marshal.load(Marshal.dump(saved))
      handle = schemas_for(datafile).get(start["schema"])
      expect(canonical(handle.starting_values(given, context: (start["context"] || {}).transform_keys(&:to_sym)))).to eq(canonical(start["startingValues"])), "start #{index}"
      # What it is given stays as it was.
      expect(given).to eq(saved)
    end
  end

  it "reads form data as JavaScript does" do
    expected["forms"].each_with_index do |form, index|
      handle = schemas_for(datafile).get(form["schema"])
      expect(canonical(handle.from_form_data(form["data"]))).to eq(canonical(form["value"])), "form #{index}"
      # Also as a hash of names to lists of texts, which keeps the texts of a name in order.
      by_name = form["data"].each_with_object({}) { |(name, text), names| (names[name] ||= []) << text }
      if by_name.length == form["data"].length
        expect(canonical(handle.from_form_data(by_name))).to eq(canonical(form["value"])), "form #{index} by name"
      end
    end
  end

  it "writes issues and flattens them as JSON the way JavaScript does" do
    expected["cases"].each do |test_case|
      result = schemas_for(datafile, test_case["context"]).validate(test_case["schema"], test_case["value"])
      expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(test_case["issues"])), test_case["schema"]
      expect(canonical(JSON.parse(result.flattened.to_json))).to eq(canonical(test_case["flattened"])), test_case["schema"]
    end
  end

  it "reads a raw urlencoded body as JavaScript does" do
    expected["forms"].each_with_index do |form, index|
      handle = schemas_for(datafile).get(form["schema"])
      expect(canonical(handle.from_form_data(form["body"]))).to eq(canonical(form["value"])), "body #{index}"
    end
    expect { schemas_for(datafile).get("subscription").from_form_data(5) }.to raise_error(ArgumentError, /raw urlencoded body/)
  end

  it "merges a server's issues, orders and flattens them as JavaScript does" do
    expected["merged"].each do |entry|
      schemas = schemas_for(datafile)
      own = entry["extra"].map { |extra| Featurevisor::Schemas::Issue.of(extra["path"], extra["code"], extra["message"]) }
      handle = schemas.get(entry["schema"]).with_input(entry["value"])
      ordered = Featurevisor::Schemas.order_issues(own + schemas.validate(entry["schema"], entry["value"]).issues, handle)
      expect(ordered.map { |issue| [issue.path, issue.code] }).to eq(entry["ordered"]), entry["schema"]
      expect(canonical(JSON.parse(Featurevisor::Schemas.flatten_issues(ordered).to_json))).to eq(canonical(entry["flattened"]))
    end
  end

  it "judges a field far past the end of a list alone, and at once" do
    expected["farIndexes"].each do |entry|
      field = schemas_for(datafile).get(entry["schema"]).with_input(entry["input"]).field(entry["field"])
      result = nil
      expect(Benchmark.realtime { result = field.validate(entry["value"]) }).to be < 1
      expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(entry["issues"])), entry["field"]
    end
  end

  it "ends wording with the application's translate as JavaScript does" do
    expected["translations"].each do |entry|
      translate = ->(issue, _info) { issue.code == "required" ? nil : "#{issue.code}|#{issue.message}" }
      schemas = Featurevisor::Schemas.create(Featurevisor.create_featurevisor(datafile: datafile, log_level: "fatal"), translate: translate)
      messages = schemas.validate(entry["schema"], entry["value"]).issues.map(&:message)
      expect(messages.sort).to eq(entry["messages"].sort), entry["schema"]
    end
  end

  it "reads each datafile set with the same revision through one handle kept from the start" do
    first = expected["updates"].first
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(first["datafile"]), log_level: "fatal")
    handle = Featurevisor::Schemas.create(f).get(first["schema"])
    expected["updates"].each_with_index do |step, index|
      f.set_datafile(JSON.generate(step["datafile"])) unless index.zero?
      result = handle.validate(step["value"])
      expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(step["issues"])), "update #{index}"
    end
  end

  it "names the issue codes and render kinds the fixture lists, no more and no fewer" do
    expect(Featurevisor::Schemas::IssueCode::ALL.sort).to eq(expected["codes"]["issues"].sort)
    expect(Featurevisor::Schemas::RenderAs::ALL.sort).to eq(expected["codes"]["renderAs"].sort)
  end

  it "runs checks in code as JavaScript does" do
    section = expected["checks"]
    section["cases"].each_with_index do |entry, index|
      asked = []
      told = lambda do |key, answer|
        lambda do |given, _info|
          asked << [key, given]
          answer
        end
      end
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(section["datafile"]), log_level: "fatal")
      refine = entry["refine"].map do |check|
        Featurevisor::Schemas::Refinement.new(key: check["key"], path: check["path"], reads: check.fetch("reads", []),
                                              message: check["message"], check: told.call(check["key"], check["answer"]))
      end
      sources = entry["optionSources"].map do |source|
        # One that says nothing of finding only searches.
        answers = source.key?("finds") ? { lookup: told.call(source["key"], source["finds"] ? "found" : nil) } : { search: ->(_query, _info) { [] } }
        Featurevisor::Schemas::OptionSource.new(key: source["key"], path: source["path"], reads: source.fetch("reads", []),
                                                message: source["message"], **answers)
      end
      handle = Featurevisor::Schemas.create(f).get(entry["schema"], refine: refine, option_sources: sources)
      one = entry.key?("input") ? handle.with_input(entry["input"]) : handle
      one = one.field(entry["field"]) if entry.key?("field")
      result = one.validate(entry["value"])
      where = "check #{index} #{entry["schema"]} #{JSON.generate(entry["value"])}"
      expect(result.issues.map { |issue| canonical(issue.as_json) }).to eq(entry["issues"].map { |issue| canonical(issue) }), "#{where} issues"
      expect(asked.map { |each| canonical(each) }.sort).to eq(entry["asked"].map { |each| canonical(each) }.sort), "#{where} asked"
      expect(handle.reads.sort).to eq(entry["reads"].sort), "#{where} reads"
      entry["dependents"].each { |path, dependents| expect(handle.dependents(path)).to eq(dependents), "#{where} dependents of #{path}" }
    end
  end

  it "lists keys in code point order" do
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(schemaVersion: "4", revision: "1", segments: {}, features: {}, variables: {},
                                                                 schemas: { "é" => { type: "string" }, "z" => { type: "string" }, "😀" => { type: "string" }, "B" => { type: "string" } }), log_level: "fatal")
    expect(Featurevisor::Schemas.create(f).keys).to eq(["B", "z", "é", "😀"])
  end

  it "judges a view's field with the entries of the objects around it as JavaScript does" do
    expected["viewFields"].each_with_index do |entry, index|
      field = schemas_for(datafile).get(entry["schema"]).with_input(entry["input"]).field(entry["field"])
      result = field.validate(entry["value"])
      expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(entry["issues"])), "view field #{index} #{entry["field"]}"
    end
  end

  it "reads form data under the mutations that apply as JavaScript does" do
    section = expected["formsUnderMutations"]
    section["cases"].each_with_index do |entry, index|
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(section["datafile"]), log_level: "fatal")
      handle = Featurevisor::Schemas.create(f).get(entry["schema"])
      context = (entry["context"] || {}).transform_keys(&:to_sym)
      expect(canonical(handle.from_form_data(entry["body"], context: context))).to eq(canonical(entry["value"])), "form under mutations #{index}"
    end
  end

  it "words the keys of an open object as JavaScript does" do
    section = expected["openKeys"]
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(section["datafile"]), log_level: "fatal")
    schemas = Featurevisor::Schemas.create(f)
    section["cases"].each_with_index do |entry, index|
      handle = schemas.get(entry["schema"])
      handle = handle.with_input(entry["input"]) if entry.key?("input")
      handle = handle.field(entry["field"]) if entry.key?("field")
      # Ruby has no public absent value, so the field's missing value is the engine's own marker.
      missing = Featurevisor::Schemas.const_get(:Values)::ABSENT
      result = entry.key?("value") || !entry.key?("field") ? handle.validate(entry["value"]) : handle.validate(missing)
      expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(entry["issues"])), "open keys #{index}"
    end
  end

  it "reads and describes by the value as JavaScript does" do
    section = expected["byValue"]
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(section["datafile"]), log_level: "fatal")
    schemas = Featurevisor::Schemas.create(f)
    section["forms"].each_with_index do |entry, index|
      handle = schemas.get(entry["schema"])
      handle = handle.with_input(entry["input"]) if entry.key?("input")
      read = handle.from_form_data(entry["body"])
      expect(canonical(read)).to eq(canonical(entry["value"])), "by value form #{index} #{entry["body"]}"
      result = schemas.get(entry["schema"]).validate(read)
      expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(entry["issues"])), "by value form #{index} issues"
    end
    section["fields"].each_with_index do |entry, index|
      context = (entry["context"] || {}).transform_keys(&:to_sym)
      instance = Featurevisor::Schemas.create(Featurevisor.create_featurevisor(datafile: JSON.generate(section["datafile"]), context: context, log_level: "fatal"))
      handle = instance.get(entry["schema"])
      handle = handle.with_input(entry["input"]) if entry.key?("input")
      handle = handle.field(entry["field"]) unless entry["field"].empty?
      where = "by value field #{index} #{entry["schema"]} #{entry["field"].inspect}"
      found = members_of(handle)
      expect(found["path"]).to eq(entry["path"]), "#{where} path"
      expect(found["renderAs"]).to eq(entry["renderAs"]), "#{where} renderAs"
      expect(canonical(found["constraints"])).to eq(canonical(entry["constraints"])), "#{where} constraints"
      expect(canonical(found["annotations"])).to eq(canonical(entry["annotations"])), "#{where} annotations"
      expect(found["reads"]).to eq(entry["reads"]), "#{where} reads"
      expect(canonical(found["dependents"])).to eq(canonical(entry["dependents"].transform_values(&:sort))), "#{where} dependents"
      expect(canonical(found["progress"])).to eq(canonical(entry["progress"])), "#{where} progress"
      next unless entry.key?("value")

      result = handle.validate(entry["value"])
      expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(entry["issues"])), "#{where} issues"
    end
    section["dependents"].each_with_index do |entry, index|
      handle = schemas.get(entry["schema"])
      expect(handle.dependents(entry["path"]).sort).to eq(entry["dependents"].sort), "by value dependents #{index} #{entry["schema"]} #{entry["path"]}"
    end
    section["starts"].each_with_index do |entry, index|
      handle = schemas.get(entry["schema"])
      expect(canonical(handle.starting_values(entry["saved"]))).to eq(canonical(entry["startingValues"])), "by value start #{index}"
    end
  end

  it "makes a version that follows a datafile that keeps its revision" do
    [expected["keptRevision"]].each_with_index do |entry, case_index|
      steps = entry["steps"]
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(steps.first["datafile"]), context: (entry["context"] || {}).transform_keys(&:to_sym), log_level: "fatal")
      handle = Featurevisor::Schemas.create(f).get(entry["schema"])
      before = handle.version
      steps.each_with_index do |step, index|
        f.set_datafile(JSON.generate(step["datafile"])) unless index.zero?
        after = handle.version
        expect(after != before).to eq(step["versionChanged"]), "kept revision #{case_index} step #{index} versionChanged"
        before = after
        expect(canonical(members_of(handle)["constraints"])).to eq(canonical(step["constraints"])), "kept revision #{case_index} step #{index} constraints"
        result = handle.validate(entry["value"])
        expect(canonical(JSON.parse(JSON.generate(result.issues)))).to eq(canonical(step["issues"])), "kept revision #{case_index} step #{index} issues"
      end
    end
  end

  it "describes fields as JavaScript does" do
    schemas = schemas_for(datafile)
    sign_up = schemas.get("signUp")
    business = sign_up.with_input({ "accountType" => "business" })
    order = schemas.get("order")
    dutch_order = order.with_input({ "country" => "nl", "payment" => "giftCard" }, context: { country: "nl", depositLimit: 500 })
    bank = schemas.get("payment").with_input({ "method" => "bank", "amount" => 5000, "cardToken" => "a" })
    moving = schemas.get("household").with_input({ "moving" => true })
    membership = schemas.get("membership").with_input({ "accountType" => "personal", "companyName" => "Acme", "nickname" => "", "seats" => nil,
                                                        "password" => "", "billing" => { "city" => 5 }, "guests" => [{ "email" => " " }] })
    member_business = schemas.get("membership").with_input({ "accountType" => "business", "companyName" => " Acme ", "nickname" => "  ",
                                                             "billing" => { "country" => "nl" }, "guests" => [{ "email" => " " }] })
    booking = schemas.get("booking")
    booking_street = booking.with_input({ "street" => "Markt", "guests" => [{ "idType" => "passport" }, {}] })
    handles = {
      "signUp" => sign_up, "accountType" => sign_up.field("accountType"), "displayName" => sign_up.field("displayName"),
      "taxId" => sign_up.field("taxId"), "businessTaxId" => business.field("taxId"), "business" => business,
      "newsletter" => sign_up.field("newsletter"), "businessNewsletter" => business.field("newsletter"),
      "checkout" => schemas.get("checkout"), "register" => schemas.get("register"), "profile" => schemas.get("profile"),
      "delivery" => schemas.get("delivery"), "deliveryExpress" => schemas.get("delivery").with_input({ "country" => "nl", "express" => true }),
      "payment" => schemas.get("payment"), "paymentIban" => schemas.get("payment").field("iban"), "paymentBank" => bank,
      "paymentBankMethod" => bank.field("method"), "household" => schemas.get("household"),
      "householdHoliday" => schemas.get("household").field("holiday"), "householdMoving" => moving, "membership" => membership,
      "membershipCompany" => membership.field("companyName"), "membershipBusiness" => member_business,
      "membershipBusinessCompany" => member_business.field("companyName"), "membershipGuest" => member_business.field("guests.0"),
      "booking" => booking, "bookingCheckIn" => booking.field("checkIn"), "bookingStreet" => booking_street,
      "bookingStreetCity" => booking_street.field("city"), "bookingStreetGuest" => booking_street.field("guests.0"),
      "subscription" => schemas.get("subscription"), "subscriptionReader" => schemas.get("subscription").field("readers[]"),
      "subscriptionNotify" => schemas.get("subscription").field("notify"), "order" => order, "dutchOrder" => dutch_order,
      "dutchOrderKind" => dutch_order.field("documentKind"),
      "membershipBusinessBilling" => member_business.field("billing").with_input({ "country" => "nl", "city" => 5 }),
      "membershipBilling" => schemas.get("membership").field("billing").with_input({ "city" => 5 }),
      "orderInNl" => schemas_for(datafile, { "country" => "nl" }).get("order")
    }
    expect(handles.keys.sort).to eq(expected["members"].keys.sort)
    handles.each do |name, handle|
      wanted = expected["members"][name]
      found = members_of(handle)
      wanted["dependents"] = wanted["dependents"].transform_values(&:sort)
      found.each do |member, value|
        next if canonical(value) == canonical(wanted[member])

        puts "MISMATCH #{name} #{member}: got #{canonical(value)[0, 300]} wanted #{canonical(wanted[member])[0, 300]}" if ENV["MEMBERS_DEBUG"]
        expect(canonical(value)).to eq(canonical(wanted[member])), "#{name} #{member}"
      end
    end
  end
end

# conformance/schemas-agreement.json: random schemas and values with the answers of the JavaScript package.
# Point FEATUREVISOR_SCHEMAS_AGREEMENT at a longer file, from scripts/generate-schemas-agreement-conformance.mjs,
# to run it instead.
RSpec.describe "Featurevisor::Schemas agreement with JavaScript" do
  include SchemasSpecHelpers

  file = ENV["FEATUREVISOR_SCHEMAS_AGREEMENT"] || File.expand_path("../conformance/schemas-agreement.json", __dir__)
  fixture = JSON.parse(File.read(file, encoding: "UTF-8"), max_nesting: false)

  # Issues as the fixture records them, without the schema they are of, sorted since no order is promised.
  def recorded(issues)
    issues.map do |issue|
      found = { "message" => issue.message, "path" => issue.path, "code" => issue.code, "params" => issue.params }
      found["mutation"] = issue.mutation if issue.mutation
      canonical(found)
    end.sort
  end

  def unordered(issues)
    issues.map { |issue| canonical(issue) }.sort
  end

  # What a value holds at a field's path, or the engine's marker for none, since Ruby has no public one.
  def value_at(value, path)
    path.split(".").reduce(value) do |current, step|
      if current.is_a?(Hash) && current.key?(step) then current[step]
      elsif current.is_a?(Array) && step.match?(/\A\d+\z/) && step.to_i < current.length then current[step.to_i]
      else break Featurevisor::Schemas.const_get(:Values)::ABSENT
      end
    end
  end

  # What a field's handle says, leaving out what says nothing, as the fixture does.
  def said(field)
    object = field.render_as == "object"
    { "annotations" => field.annotations,
      "constraints" => object ? field.field_constraints.transform_values { |value| constraints_of(value) } : constraints_of(field.constraints),
      "options" => object ? field.field_options.transform_values { |list| list.map(&:fields) } : field.options.map(&:fields),
      "renderAs" => field.render_as, "excluded" => field.excluded? }.reject { |_name, value| value.nil? || value == false || value == {} || value == [] }
  end

  it "is the version this runner knows" do
    expect(fixture["kind"]).to eq("featurevisor.schemas-agreement")
    expect(fixture["schemaVersion"]).to eq(2)
    expect(fixture["cases"]).not_to be_empty
  end

  fixture["cases"].each_with_index do |test_case, index|
    it "case #{index}" do
      datafile = { schemaVersion: "4", revision: "1", segments: fixture["segments"], features: {}, variables: fixture["variables"],
                   schemas: test_case["schemas"] }
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(datafile), context: test_case["context"].transform_keys(&:to_sym),
                                           log_level: "fatal")
      handle = Featurevisor::Schemas.create(f).get("form")
      expect(handle.reads.sort).to eq(test_case["reads"].sort)
      test_case["values"].each_with_index do |expected, position|
        where = "value #{position}: #{JSON.generate(test_case["schemas"])} #{JSON.generate(test_case["context"])} #{JSON.generate(expected["value"])}"
        value = Marshal.load(Marshal.dump(expected["value"]))
        view = handle.with_input(value)
        result = handle.validate(value)
        expect(recorded(result.issues)).to eq(unordered(expected["issues"])), "#{where} issues"
        if result.valid?
          expect(canonical(result.value)).to eq(canonical(expected["validated"])), "#{where} validated"
        else
          flat = result.flattened.as_json
          sorted = ->(fields) { fields.transform_values(&:sort) }
          expect(flat["formErrors"].sort).to eq(expected["flat"]["formErrors"].sort), "#{where} form errors"
          expect(canonical(sorted.call(flat["fieldErrors"]))).to eq(canonical(sorted.call(expected["flat"]["fieldErrors"]))), "#{where} field errors"
          places = Featurevisor::Schemas.order_issues(result.issues, view).map(&:path)
          expect(places.chunk_while { |one, other| one == other }.map(&:first)).to eq(expected["ordered"]), "#{where} ordered"
        end
        expect(value).to eq(expected["value"]), "#{where} changed the value given"
        expect(canonical(view.payload)).to eq(canonical(expected["payload"])), "#{where} payload"
        expect(canonical(view.progress.as_json)).to eq(canonical(expected["progress"])), "#{where} progress"
        expect(canonical(handle.starting_values(value))).to eq(canonical(expected["startingValues"])), "#{where} starting values"
        expect(canonical(handle.from_form_data(expected["post"]))).to eq(canonical(expected["posted"])), "#{where} posted"
        expected["fields"].each do |path, wanted|
          field = view.field(path)
          expect(canonical(said(field))).to eq(canonical(wanted.except("dependents", "issues"))), "#{where} field #{path}"
          expect(handle.dependents(path).sort).to eq(wanted.fetch("dependents", []).sort), "#{where} field #{path} dependents"
          issues = field.validate(value_at(value, path)).issues
          expect(recorded(issues)).to eq(unordered(wanted.fetch("issues", []))), "#{where} field #{path} issues"
        end
      end
    end
  end
end
