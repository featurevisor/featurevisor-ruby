require "json"
require "featurevisor"

# Runs conformance/sdk-package-conditions.json: conditions in a package evaluation, as packages answer them.
RSpec.describe "package conditions conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../conformance/sdk-package-conditions.json", __dir__), encoding: "UTF-8"),
                       symbolize_names: true)

  # A copy of a value decoded with symbol keys, or with text keys. Wrapped in a list, so a
  # bare value round trips too.
  symbol_keys = ->(value) { JSON.parse(JSON.generate([value]), symbolize_names: true)[0] }
  text_keys = ->(value) { JSON.parse(JSON.generate([value]))[0] }

  # A package gives its conditions as JSON text, as Core writes them, or as hashes
  # with symbol keys or text keys. Text stays as written.
  shapes = {
    "text" => ->(conditions) { conditions.is_a?(String) ? conditions : JSON.generate(conditions) },
    "symbol keys" => ->(conditions) { conditions.is_a?(String) ? conditions : symbol_keys.call(conditions) },
    "text keys" => ->(conditions) { conditions.is_a?(String) ? conditions : text_keys.call(conditions) }
  }

  # A package that keeps its conditions as a hash, with symbol keys or text keys, and
  # changes it in place: how to copy a value into it, and how to name a key of it.
  kept = {
    "symbol keys" => [symbol_keys, ->(step) { step.is_a?(String) ? step.to_sym : step }],
    "text keys" => [text_keys, ->(step) { step }]
  }

  it "is the version this runner knows" do
    expect(fixture[:kind]).to eq("featurevisor.sdk-package-conditions")
    expect(fixture[:schemaVersion]).to eq(3)
    expect(fixture[:cases]).not_to be_empty
  end

  # A fresh instance for each form, so each reports what it reports on its own. Yields a
  # match and the reports of unknown constructs. Any other diagnostic fails the case for
  # another reason.
  define_method(:run_case) do |test_case, &block|
    reports = []
    others = []
    f = Featurevisor.create_featurevisor(datafile: JSON.generate(fixture[:datafile]), context: fixture[:context], log_level: "warn",
                                         on_diagnostic: lambda { |diagnostic|
                                           if diagnostic[:code] == "condition_unsupported"
                                             details = diagnostic[:details]
                                             reports << { entityType: details[:entityType], entityKey: details[:entityKey] }
                                           else
                                             others << diagnostic[:code]
                                           end
                                         })
    if test_case.key?(:module)
      added = test_case[:module][:context]
      # A module whose before_evaluation merges this context over every evaluation's.
      f.add_module(name: "context", before_evaluation: ->(options) { options.merge(context: options[:context].merge(added)) })
    end
    api = nil
    f.add_module(name: "package", setup: ->(module_api) { api = module_api })
    input = (test_case[:input] || {}).transform_keys(&:to_s)
    # An absent key reads as nothing, which differs from null.
    read = ->(path) { input.key?(path) ? input[path] : Featurevisor::Conditions.missing_value }
    match = lambda do |conditions, key, names|
      # Readers in the order given, which a hash keeps.
      readers = names.to_h { |name| [name, read] }
      api[:read].call({ type: "schema", key: key, context: test_case[:context] || {} }) do |scope|
        scope.match_conditions(conditions, readers)
      end
    end
    block.call(match, reports)
    expect(others).to eq([])
    f.close
  end

  fixture[:cases].each do |test_case|
    if test_case.key?(:calls)
      kept.each do |shape, (copy, step_for)|
        it "#{test_case[:name]} (#{shape})" do
          run_case(test_case) do |match, reports|
            # One conditions hash the package keeps and changes in place, as a package holding its own may.
            conditions = copy.call(test_case[:conditions])
            test_case[:calls].each_with_index do |call, index|
              (call[:patch] || []).each do |patch|
                steps = patch[:path].map(&step_for)
                target = steps[0...-1].reduce(conditions) { |node, step| node[step] }
                target[steps[-1]] = copy.call(patch[:value])
              end
              reports.clear
              names = call[:readers] || (test_case.key?(:input) ? ["input"] : [])
              expect(match.call(conditions, call[:key] || "subject", names)).to be(call[:expected]), "call #{index}"
              expect(reports).to eq(call[:reports] || []), "call #{index}"
            end
          end
        end
      end
      next
    end

    shapes.each do |shape, prepare|
      it "#{test_case[:name]} (#{shape})" do
        run_case(test_case) do |match, reports|
          conditions = prepare.call(test_case[:conditions])
          names = test_case.key?(:input) ? ["input"] : []
          # Twice, so a cached answer is the answer, each in a package evaluation as a package makes one.
          2.times { expect(match.call(conditions, "subject", names)).to be(test_case[:expected]) }
          expect(reports).to eq(test_case[:reports] || [])
        end
      end
    end
  end

  # What a package's evaluation reads as a condition's valueFrom does, each read twice on its own instance.
  it "has reads" do
    expect(fixture[:reads]).not_to be_empty
  end

  (fixture[:reads] || []).each do |test_case|
    it "reads #{test_case[:name]}" do
      reported = []
      f = Featurevisor.create_featurevisor(datafile: JSON.generate(fixture[:datafile]), context: fixture[:context], log_level: "warn",
                                           on_diagnostic: ->(diagnostic) { reported << diagnostic[:code] })
      if test_case.key?(:module)
        added = test_case[:module][:context]
        f.add_module(name: "context", before_evaluation: ->(options) { options.merge(context: options[:context].merge(added)) })
      end
      api = nil
      f.add_module(name: "package", setup: ->(module_api) { api = module_api })
      2.times do
        value = api[:read].call({ type: "schema", key: "subject", context: test_case[:context] || {} }) do |scope|
          scope.read(test_case[:source])
        end
        if test_case[:missing]
          expect(value).to equal(Featurevisor::Conditions.missing_value)
        else
          expect(value).to eq(test_case[:expected])
        end
      end
      expect(reported - (test_case[:diagnostics] || [])).to eq([])
      f.close
    end
  end
end
