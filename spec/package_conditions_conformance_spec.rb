require "json"
require "featurevisor"

# Runs conformance/sdk-package-conditions.json: match_conditions with readers, as packages call it.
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
      api = nil
      f.add_module(name: "package", setup: ->(module_api) { api = module_api })
      options = nil
      if test_case.key?(:input)
        input = test_case[:input].transform_keys(&:to_s)
        # An absent key reads as nothing, which differs from null.
        options = { readers: { input: ->(path) { input.key?(path) ? input[path] : Featurevisor::Conditions.missing_value } } }
      end
      # Twice, so a cached answer is the answer.
      2.times do
        matched = options ? api[:match_conditions].call(test_case[:conditions], test_case[:context] || {}, options)
                          : api[:match_conditions].call(test_case[:conditions], test_case[:context] || {})
        expect(matched).to be(test_case[:expected])
      end
    end
  end
end
