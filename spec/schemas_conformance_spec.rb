require "featurevisor-schemas"
require "json"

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
end

# Runs conformance/schemas-validation.json, the cases every schemas package passes.
RSpec.describe "Featurevisor::Schemas validation conformance" do
  include SchemasSpecHelpers

  fixture = JSON.parse(File.read(File.expand_path("../conformance/schemas-validation.json", __dir__), encoding: "UTF-8"), max_nesting: false)

  it "is the version this runner knows" do
    expect(fixture["kind"]).to eq("featurevisor.schemas-validation")
    expect(fixture["schemaVersion"]).to eq(2)
  end

  fixture["cases"].each do |test_case|
    it test_case["name"] do
      datafile = { schemaVersion: "4", revision: "1", segments: test_case["segments"] || {}, features: {}, variables: {},
                   schemas: test_case["schemas"] }
      diagnostics = []
      # Errors reach on_diagnostic only at their own level or below.
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(datafile),
                                           context: (test_case["context"] || {}).transform_keys(&:to_sym), log_level: "error",
                                           on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
      schemas = Featurevisor::Schemas.create(f)
      expected = test_case["issues"].map { |issue| canonical(issue.slice("code", "path", "params", "mutation")) }.sort
      # Twice, so a compiled schema answers as a fresh one does.
      2.times do
        actual = schemas.validate(test_case["schema"], test_case["value"]).issues.map { |issue| portable(issue) }.sort
        expect(actual).to eq(expected)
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

  it "describes fields as JavaScript does" do
    schemas = schemas_for(datafile)
    sign_up = schemas.get("signUp")
    business = sign_up.with_input({ "accountType" => "business" })
    handles = { "signUp" => sign_up, "accountType" => sign_up.field("accountType"), "displayName" => sign_up.field("displayName"),
                "taxId" => sign_up.field("taxId"), "businessTaxId" => business.field("taxId"), "business" => business,
                "newsletter" => sign_up.field("newsletter"), "businessNewsletter" => business.field("newsletter"),
                "checkout" => schemas.get("checkout"), "register" => schemas.get("register"),
                "profile" => schemas.get("profile") }
    constraints = lambda do |value|
      { "required" => value.required || nil, "minLength" => value.min_length, "maxLength" => value.max_length,
        "min" => value.min, "max" => value.max, "step" => value.step, "multiple" => value.multiple || nil }.compact
    end
    handles.each do |name, handle|
      wanted = expected["members"][name]
      expect(handle.path).to eq(wanted["path"]), name
      expect(handle.fields.map(&:name)).to eq(wanted["fieldKeys"]), name
      expect(handle.render_as).to eq(wanted["renderAs"]), name
      expect(handle.reads).to eq(wanted["reads"]), name
      expect(canonical(handle.annotations)).to eq(canonical(wanted["annotations"])), name
      if handle.render_as == "object"
        actual_constraints = handle.field_constraints.transform_values { |value| constraints.call(value) }
        actual_options = handle.field_options.transform_values { |options| options.map(&:fields) }
      else
        actual_constraints = constraints.call(handle.constraints)
        actual_options = handle.options.map(&:fields)
      end
      expect(canonical(actual_constraints)).to eq(canonical(wanted["constraints"])), name
      expect(canonical(actual_options)).to eq(canonical(wanted["options"])), name
    end
  end
end
