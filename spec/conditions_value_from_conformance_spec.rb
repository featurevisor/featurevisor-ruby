# frozen_string_literal: true

require "json"
require "featurevisor"

# Runs conformance/conditions-value-from.json: comparisons whose other side is read
# through valueFrom, and conditions this SDK does not know failing closed.
RSpec.describe "conditions valueFrom conformance" do
  path = File.expand_path("../conformance/conditions-value-from.json", __dir__)
  fixture = JSON.parse(File.read(path, encoding: "UTF-8"), symbolize_names: true)

  it "is the version this runner knows" do
    expect(fixture[:version]).to eq(1)
    expect(fixture[:cases].length).to eq(81)
    expect(fixture[:cases].map { |test_case| test_case[:group] }.uniq.sort).to eq(%w[attribute feature known unsupported variable])
  end

  fixture[:cases].each do |test_case|
    it test_case[:name] do
      diagnostics = []
      # Text, as an application reads a datafile, so the fixture is never changed.
      datafile = JSON.generate(test_case[:datafile])
      f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "warn",
                                           on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
      # A datafile that fails to load must never pass as an evaluation error.
      expect(f.get_revision).to eq(test_case[:datafile][:revision])
      expected = test_case[:expected]
      # Twice, so a cached answer is the answer and each diagnostic comes once.
      2.times do
        evaluation = if test_case[:type] == "flag"
                       f.evaluate_flag("subject", test_case[:context])
                     else
                       f.evaluate_variable("subject", test_case[:context])
                     end
        expected.each do |field, value|
          # The evaluation's fields in Ruby's names, such as rule_key for ruleKey.
          name = field.to_s.gsub(/([A-Z])/) { "_#{Regexp.last_match(1).downcase}" }.to_sym
          expect(evaluation[name]).to eq(value), field.to_s
        end
      end
      unsupported = diagnostics.select { |diagnostic| diagnostic[:code] == "condition_unsupported" }
      expect(unsupported.length).to eq(test_case[:diagnostics].length)
      unsupported.zip(test_case[:diagnostics]).each do |actual, wanted|
        expect(actual[:level]).to eq(wanted[:level])
        wanted[:details].each { |name, value| expect(actual[:details][name]).to eq(value), name.to_s }
        # The construct is free text, but always there.
        expect(actual[:details][:construct]).to be_a(String)
      end
      # No other warning or error, except an error where the evaluation is one.
      others = diagnostics.reject do |diagnostic|
        diagnostic[:code] == "condition_unsupported" || (diagnostic[:level] == "error" && expected[:reason] == "error")
      end
      expect(others).to eq([])
      f.close
    end
  end
end
