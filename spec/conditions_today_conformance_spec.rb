# frozen_string_literal: true

require "json"
require "featurevisor"

# Runs conformance/conditions-today.json: every operator against a literal value,
# with the attribute matching, not matching, of another type, missing and null.
# Comparisons with a literal value keep these answers.
RSpec.describe "conditions today conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../conformance/conditions-today.json", __dir__), encoding: "UTF-8"),
                       symbolize_names: true)

  it "is the version this runner knows" do
    expect(fixture[:version]).to eq(1)
    expect(fixture[:cases].length).to eq(168)
  end

  it "answers every case through the condition matcher" do
    reader = Featurevisor.const_get(:InstanceEvaluationDataProvider).new(
      datafile: { schemaVersion: "4", revision: "conditions-today", segments: {}, features: {} },
      diagnostics: Featurevisor.const_get(:DiagnosticReporter).new(level: "fatal")
    )
    fixture[:cases].each do |test_case|
      expect(reader.all_conditions_are_matched(test_case[:condition], test_case[:context])).to eq(test_case[:expected]),
                                                                                                test_case[:name]
    end
  end

  it "answers every case as a rule" do
    fixture[:cases].each do |test_case|
      diagnostics = []
      f = Featurevisor.create_featurevisor(
        datafile: {
          schemaVersion: "4", revision: "conditions-today", segments: {},
          features: { subject: { bucketBy: "userId", traffic: [
            { key: "subject", conditions: test_case[:condition], percentage: 100_000 }
          ] } }
        },
        log_level: "warn",
        on_diagnostic: ->(diagnostic) { diagnostics << diagnostic }
      )
      # Twice, so a cached answer is the answer.
      2.times do
        expect(f.is_enabled("subject", test_case[:context].merge(userId: "user-1"))).to eq(test_case[:expected]), test_case[:name]
      end
      expect(diagnostics).to eq([]), test_case[:name]
    end
  end
end
