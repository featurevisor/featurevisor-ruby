require "featurevisor-schemas"
require "json"

# Runs conformance/schemas-evaluations.json: what a schema validation tells modules
# through the evaluation contract, and the result built from what comes back.
RSpec.describe "Featurevisor::Schemas evaluations conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../conformance/schemas-evaluations.json", __dir__), encoding: "UTF-8"),
                       symbolize_names: true)
  # A kind or a version this runner does not know runs no case, and fails the example below.
  known_fixture = fixture[:kind] == "featurevisor.schemas-evaluations" && fixture[:schemaVersion] == 1

  # Issues by path, code and mutation, in a stable order.
  canonical = ->(issues) { issues.map { |issue| issue.slice(:path, :code, :mutation).compact }.sort_by { |item| JSON.generate(item) } }

  # Whether the issues found are the issues expected, in any order, each by its path and
  # code, and by its mutation only when that expected issue gives one.
  matched = lambda do |actual, expected|
    left = actual.map { |issue| { path: issue[:path], code: issue[:code], mutation: issue[:mutation] } }
    expected.all? do |want|
      index = left.index do |issue|
        issue[:path] == want[:path] && issue[:code] == want[:code] && (!want.key?(:mutation) || issue[:mutation] == want[:mutation])
      end
      index && left.delete_at(index)
    end && left.empty?
  end

  # An observation with its schema details' issues in a stable order, since engines list them in their own.
  sorted = lambda do |observation|
    value = observation[:value]
    next observation unless observation[:type] == "schema" && value.is_a?(Hash) && value[:issues]

    observation.merge(value: value.merge(issues: canonical.call(value[:issues])))
  end

  it "is a fixture this runner knows" do
    expect(fixture[:kind]).to eq("featurevisor.schemas-evaluations")
    expect(fixture[:schemaVersion]).to eq(1)
    expect(fixture[:cases]).not_to be_empty
  end

  (known_fixture ? fixture[:cases] : []).each do |test_case|
    it test_case[:name] do
      observations = []
      diagnostics = []
      f = Featurevisor.create_featurevisor(datafile: fixture[:datafile], context: fixture[:context], log_level: "warn",
                                           on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
      # Every module the case describes, read before any is added, refusing what this runner does not know.
      modules = (test_case[:modules] || []).each_with_index.map do |spec, index|
        unknown = spec.keys - [:afterEvaluation]
        raise ArgumentError, "Unknown module phases #{unknown}" unless unknown.empty?

        after = spec[:afterEvaluation]
        parts = after.keys - %i[type set]
        raise ArgumentError, "Unknown afterEvaluation parts #{parts}" unless parts.empty?

        { name: "case-module-#{index}",
          after_evaluation: ->(evaluation, _options) { evaluation[:type] == after[:type] ? evaluation.merge(after[:set]) : evaluation } }
      end
      modules.each { |mod| expect(f.add_module(mod)).not_to be_nil }
      f.add_module(
        name: "recorder",
        observe_evaluation: lambda { |evaluation, options|
          observation = { type: evaluation[:type], key: evaluation[:key], source: options[:source], reason: evaluation[:reason] }
          value = evaluation[:type] == "flag" ? evaluation[:enabled] : evaluation[:details]
          # As JSON has it, so a path's keys and indexes compare as the fixture writes them.
          observation[:value] = JSON.parse(JSON.generate([value]), symbolize_names: true).first unless value.nil?
          observations << observation
        }
      )
      result = Featurevisor::Schemas.create(f).validate(test_case[:schema], test_case[:value])
      issues = result.issues.map { |issue| { path: issue.path, code: issue.code, mutation: issue.mutation } }

      expect(matched.call(issues, test_case[:issues])).to be(true), "issues #{issues.inspect}"
      expect(observations.map(&sorted)).to eq(test_case[:observations].map(&sorted))
      # A case without diagnostics expects none.
      expect(diagnostics.sort).to eq((test_case[:diagnostics] || []).sort)
      f.close
    end
  end
end
