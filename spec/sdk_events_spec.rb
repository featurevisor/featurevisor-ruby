require "featurevisor"
require "json"

# Runs conformance/sdk-events.json: the keys of context_set and the segments of datafile_set.
RSpec.describe "Featurevisor event details conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../conformance/sdk-events.json", __dir__), encoding: "UTF-8"))

  # Event details read as JSON does, with their lists sorted, since key order differs across platforms.
  def unordered(details)
    copy = JSON.parse(JSON.generate(details))
    %w[keys features variables segments].each do |field|
      copy[field] = copy[field].sort if copy[field].is_a?(Array)
    end
    copy["sections"] = copy["sections"].transform_values(&:sort) if copy["sections"].is_a?(Hash)
    copy
  end

  it "is the version this runner knows" do
    expect(fixture["kind"]).to eq("featurevisor.sdk-events")
    expect(fixture["schemaVersion"]).to eq(1)
  end

  it "lists the keys context_set changed" do
    fixture["contextCases"].each do |test_case|
      root = Featurevisor.create_featurevisor(context: test_case["context"].transform_keys(&:to_sym), log_level: "fatal")
      child = root.spawn((test_case["childContext"] || {}).transform_keys(&:to_sym))
      events = []
      root.on("context_set") { |details| events << details }
      child.on("context_set") { |details| events << details }

      test_case["operations"].each_with_index do |operation, index|
        events.clear
        target = operation["target"] == "child" ? child : root
        target.set_context(operation["context"].transform_keys(&:to_sym), operation["replace"])
        expect(events.map { |event| unordered(event) }).to eq([unordered(operation["expect"])]),
                                                            "#{test_case["name"]}: operation #{index}"
      end
    end
  end

  it "lists the segments datafile_set changed" do
    fixture["datafileCases"].each do |test_case|
      options = { log_level: "fatal" }
      options[:datafile] = JSON.generate(test_case["initial"]["datafile"]) if test_case["initial"]
      f = Featurevisor.create_featurevisor(**options)
      events = []
      f.on("datafile_set") { |details| events << details }

      test_case["operations"].each_with_index do |operation, index|
        events.clear
        expect(f.set_datafile(JSON.generate(operation["datafile"]), operation["replace"])).to be(true)
        expect(events.map { |event| unordered(event) }).to eq([unordered(operation["expect"])]),
                                                            "#{test_case["name"]}: operation #{index}"
      end
    end
  end

  it "compares Ruby values as an application reads them" do
    account = { plan: "pro" }
    f = Featurevisor.create_featurevisor(context: { age: 30, account: account, beta: true }, log_level: "fatal")
    keys = []
    f.on("context_set") { |details| keys << details[:keys] }

    # An Integer and a Float holding the same number, and an equal hash, keep their values.
    f.set_context(age: 30.0, account: { plan: "pro" })
    # true is not 1, and a string is not a symbol.
    f.set_context(beta: 1)
    f.set_context(account: { plan: :pro })
    # The same hash given again may have been changed in place.
    nested = { plan: "pro" }
    f.set_context(account: nested)
    nested[:plan] = "basic"
    f.set_context(account: nested)
    # So may the stored context given back.
    stored = f.get_context
    f.set_context(stored, true)

    expect(keys[0]).to eq([])
    expect(keys[1]).to eq([:beta])
    expect(keys[2]).to eq([:account])
    expect(keys[4]).to eq([:account])
    expect(keys[5].sort).to eq(%i[account age beta])
  end

  it "works the keys out only for someone who reads them" do
    diagnostics = []
    f = Featurevisor.create_featurevisor(log_level: "debug", on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
    f.set_context(country: "nl")
    context_set = diagnostics.find { |diagnostic| diagnostic[:code] == "context_set" }
    expect(context_set[:details][:keys]).to eq([:country])
  end
end
