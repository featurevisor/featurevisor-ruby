require "json"
require "featurevisor"

# Runs conformance/sdk-package-conditions.json: conditions in a package evaluation, as packages answer them.
RSpec.describe "package conditions conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../conformance/sdk-package-conditions.json", __dir__), encoding: "UTF-8"),
                       symbolize_names: true)

  it "is the version this runner knows" do
    expect(fixture[:kind]).to eq("featurevisor.sdk-package-conditions")
    expect(fixture[:schemaVersion]).to eq(1)
    expect(fixture[:cases]).not_to be_empty
  end

  fixture[:cases].each do |test_case|
    it test_case[:name] do
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(fixture[:datafile]), context: fixture[:context], log_level: "fatal")
      if test_case.key?(:module)
        added = test_case[:module][:context]
        # A module whose before_evaluation merges this context over every evaluation's.
        f.add_module(name: "context", before_evaluation: ->(options) { options.merge(context: options[:context].merge(added)) })
      end
      api = nil
      f.add_module(name: "package", setup: ->(module_api) { api = module_api })
      readers = {}
      if test_case.key?(:input)
        input = test_case[:input].transform_keys(&:to_s)
        # An absent key reads as nothing, which differs from null.
        readers["input"] = ->(path) { input.key?(path) ? input[path] : Featurevisor::Conditions.missing_value }
      end
      # Twice, so a cached answer is the answer, each in a package evaluation as a package makes one.
      2.times do
        matched = api[:evaluate].call({ type: "schema", key: "subject", context: test_case[:context] || {} }) do |scope|
          scope.match_conditions(test_case[:conditions], readers)
        end
        expect(matched).to be(test_case[:expected])
      end
    end
  end
end
