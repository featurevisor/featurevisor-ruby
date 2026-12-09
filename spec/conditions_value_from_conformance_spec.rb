# frozen_string_literal: true

require "json"
require "featurevisor"

# Runs conformance/conditions-value-from.json: comparisons whose other side is read
# through valueFrom, and conditions this SDK does not know failing closed.
RSpec.describe "conditions valueFrom conformance" do
  path = File.expand_path("../conformance/conditions-value-from.json", __dir__)
  fixture = JSON.parse(File.read(path, encoding: "UTF-8"), symbolize_names: true)

  it "is the version this runner knows" do
    expect(fixture[:version]).to eq(3)
    expect(fixture[:cases].length).to eq(112)
    expect(fixture[:cases].map { |test_case| test_case[:name] }.uniq.length).to eq(fixture[:cases].length)
    expect(fixture[:cases].map { |test_case| test_case[:group] }.uniq.sort).to eq(%w[attribute feature known malformed unsupported update variable])
  end

  fixture[:cases].each do |test_case|
    it test_case[:name] do
      # Diagnostics go to the step running now: the case itself, then each of its updates.
      step = test_case
      diagnostics = []
      others = []
      collect = lambda do |diagnostic|
        if diagnostic[:code] == "condition_unsupported"
          diagnostics << diagnostic
        # A warning the case tolerates, which an SDK may give any number of times or not at all.
        elsif diagnostic[:level] == "warn" && (test_case[:tolerated] || []).include?(diagnostic[:code])
          nil
        # No other warning or error, except an error where the evaluation is one.
        elsif !(diagnostic[:level] == "error" && step[:expected][:reason] == "error")
          others << diagnostic
        end
      end
      # Text, as an application reads a datafile, so the fixture is never changed.
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(test_case[:datafile]), log_level: "warn", on_diagnostic: collect)
      # A datafile that fails to load must never pass as an evaluation error.
      expect(f.get_revision).to eq(test_case[:datafile][:revision])
      check = lambda do |name|
        # Twice, so a cached answer is the answer and each diagnostic comes once.
        2.times do
          evaluation = if test_case[:type] == "flag"
                         f.evaluate_flag("subject", test_case[:context])
                       else
                         f.evaluate_variable("subject", test_case[:context])
                       end
          step[:expected].each do |field, value|
            # The evaluation's fields in Ruby's names, such as rule_key for ruleKey.
            key = field.to_s.gsub(/([A-Z])/) { "_#{Regexp.last_match(1).downcase}" }.to_sym
            expect(evaluation[key]).to eq(value), "#{name}: #{field}"
          end
        end
        expect(diagnostics.length).to eq(step[:diagnostics].length), name
        diagnostics.zip(step[:diagnostics]).each do |actual, wanted|
          expect(actual[:level]).to eq(wanted[:level]), name
          wanted[:details].each { |detail, value| expect(actual[:details][detail]).to eq(value), "#{name}: #{detail}" }
          # The construct is free text, but always there.
          expect(actual[:details][:construct]).to be_a(String), name
        end
      end
      check.call("first datafile")
      (test_case[:updates] || []).each_with_index do |update, index|
        step = update
        diagnostics.clear
        # Merged, or replacing, as the update says, its loading reported with it.
        expect(f.set_datafile(JSON.generate(update[:datafile]), update[:replace])).to be(true), "update #{index}"
        expect(f.get_revision).to eq(update[:datafile][:revision]), "update #{index}"
        check.call("update #{index}")
      end
      expect(others).to eq([])
      f.close
    end
  end
end
