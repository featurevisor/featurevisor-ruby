require "featurevisor"
require "json"

# Runs conformance/sdk-sections.json: sections change no evaluation, and modules read them by entry.
RSpec.describe "Featurevisor sections conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../conformance/sdk-sections.json", __dir__), encoding: "UTF-8"))

  def datafile_of(value)
    value.is_a?(String) ? value : JSON.generate(value)
  end

  it "is the version this runner knows" do
    expect(fixture["kind"]).to eq("featurevisor.sdk-sections")
    expect(fixture["schemaVersion"]).to eq(1)
  end

  it "changes no evaluation" do
    fixture["evaluationCases"].each do |test_case|
      f = Featurevisor.create_featurevisor(datafile: datafile_of(test_case["datafile"]),
                                           context: (test_case["context"] || {}).transform_keys(&:to_sym),
                                           log_level: "fatal")
      2.times do
        test_case["results"].each do |result|
          args = result["args"]
          actual = case result["method"]
                   when "isEnabled" then f.is_enabled(args[0])
                   when "getVariation" then f.get_variation(args[0])
                   else f.get_variable(*args)
                   end
          expect(actual).to eq(result["value"]), "#{test_case["name"]}: #{result["method"]} #{args}"
        end
      end
    end
  end

  it "carries sections through merge and replace" do
    fixture["carriageCases"].each do |test_case|
      f = Featurevisor.create_featurevisor(datafile: datafile_of(test_case["initial"]["datafile"]), log_level: "fatal")
      api = nil
      f.add_module(name: "sections", setup: ->(module_api) { api = module_api })
      events = []
      f.on("datafile_set", ->(details) { events << details })

      check = lambda do |expected, details|
        if expected.key?("sections")
          expect(details[:sections].keys.sort).to eq(expected["sections"].keys.sort)
          expected["sections"].each { |name, keys| expect(details[:sections][name].sort).to eq(keys.sort) }
        end
        (expected["entryKeys"] || {}).each do |section, keys|
          expect(api[:get_entry_keys].call(section).sort).to eq(keys.sort), "#{test_case["name"]}: entry keys of #{section}"
        end
        (expected["entries"] || []).each do |entry|
          actual = api[:get_entry].call(entry["section"], entry["key"])
          wanted = entry["value"].nil? ? nil : JSON.parse(JSON.generate(entry["value"]), symbolize_names: true)
          expect(actual).to eq(wanted), "#{test_case["name"]}: #{entry}"
        end
      end

      check.call(test_case["expectInitial"], nil)
      test_case["operations"].each do |operation|
        expect(operation["action"]).to eq("setDatafile")
        f.set_datafile(datafile_of(operation["datafile"]), operation["replace"])
        check.call(operation["expect"], events.last)
      end
    end
  end
end
