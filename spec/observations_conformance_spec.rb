require "json"
require "featurevisor"

# Runs conformance/sdk-observations.json: what observe_evaluation sees, as the
# evaluation contract pins it, with the modules each case describes as data.
RSpec.describe "observations conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../conformance/sdk-observations.json", __dir__), encoding: "UTF-8"),
                       symbolize_names: true)
  # A kind or a version this runner does not know runs no case, and fails the example below.
  known_fixture = fixture[:kind] == "featurevisor.sdk-observations" && fixture[:schemaVersion] == 1

  # The module behaviours this runner builds, by phase. A case naming any other fails
  # before a module is added, so a fixture that grows fails clearly.
  known = {
    beforeEvaluation: %i[context throwFor featureKey],
    afterEvaluation: %i[type set throwFor],
    bucketKey: %i[throws],
    observeEvaluation: %i[throws]
  }

  module_of = lambda do |spec, index|
    raise ArgumentError, "A module is described as a hash, not #{spec.inspect}" unless spec.is_a?(Hash)

    spec.each do |phase, parts|
      raise ArgumentError, "Unknown module phase #{phase}" unless known.key?(phase)

      parts.each_key { |part| raise ArgumentError, "Unknown #{phase} part #{part}" unless known[phase].include?(part) }
    end
    mod = { name: "case-module-#{index}" }
    if (before = spec[:beforeEvaluation])
      mod[:before_evaluation] = lambda do |options|
        feature_key = options[:feature_key]
        key = feature_key.nil? ? (options[:key] || options[:variable_key]) : feature_key
        throw_for = before[:throwFor]
        raise "module failed" if throw_for && options[:type] == throw_for[:type] && key == throw_for[:key]

        changed = options
        changed = changed.merge(context: changed[:context].merge(before[:context])) if before[:context]
        redirect = feature_key && before[:featureKey]&.[](feature_key.to_sym)
        changed = changed.merge(feature_key: redirect) if redirect
        changed
      end
    end
    if (after = spec[:afterEvaluation])
      mod[:after_evaluation] = lambda do |evaluation, _options|
        throw_for = after[:throwFor]
        raise "module failed" if throw_for && evaluation[:type] == throw_for[:type] && evaluation[:key] == throw_for[:key]

        after[:set] && evaluation[:type] == after[:type] ? evaluation.merge(after[:set]) : evaluation
      end
    end
    mod[:bucket_key] = ->(_options) { raise "bucket key failed" } if spec.dig(:bucketKey, :throws)
    mod[:observe_evaluation] = ->(_evaluation, _options) { raise "observer failed" } if spec.dig(:observeEvaluation, :throws)
    mod
  end

  # What an observation records: the envelope, the getter's value or the package's
  # details, left out when absent, and the context values the case asks for.
  observed = lambda do |evaluation, options, keys|
    record = { type: evaluation[:type], key: evaluation[:key], source: options[:source], reason: evaluation[:reason] }
    case evaluation[:type]
    when "flag" then record[:value] = evaluation[:enabled] if evaluation.key?(:enabled)
    when "variation"
      if evaluation.key?(:variation_value)
        record[:value] = evaluation[:variation_value]
      elsif evaluation[:variation].is_a?(Hash)
        record[:value] = evaluation[:variation][:value]
      end
    when "variable" then record[:value] = evaluation[:variable_value] if evaluation.key?(:variable_value)
    else record[:value] = evaluation[:details] if evaluation.key?(:details)
    end
    record[:context] = keys.to_h { |key| [key.to_sym, options[:context][key.to_sym]] } unless keys.empty?
    record
  end

  methods = {
    isEnabled: :is_enabled, getVariation: :get_variation, getVariable: :get_variable,
    getFeatureEvaluations: :get_feature_evaluations, getVariableEvaluations: :get_variable_evaluations
  }

  # The callback of an evaluate call: it matches the entry's conditions, and with catch,
  # rescues a failure and then always matches then, rescuing again.
  answer = lambda do |entry, scope|
    matched = nil
    if entry[:catch]
      begin
        matched = scope.match_conditions(entry[:conditions])
      rescue StandardError
        # The callback rescues, and still cannot answer in part.
      end
      begin
        scope.match_conditions(entry[:then]) if entry.key?(:then)
      rescue StandardError
        # Every condition after a failure fails too.
      end
    else
      matched = scope.match_conditions(entry[:conditions])
    end
    details = { matched: matched }
    details[:region] = scope.context[:region] if scope.context.key?(:region)
    { reason: "answered", details: details }
  end

  it "is the fixture this runner reads" do
    expect(fixture[:kind]).to eq("featurevisor.sdk-observations")
    expect(fixture[:schemaVersion]).to eq(1)
    expect(fixture[:cases]).not_to be_empty
  end

  (known_fixture ? fixture[:cases] : []).each do |test_case|
    it test_case[:name] do
      observations = []
      after_evaluation = []
      diagnostics = []
      # Every module the case describes, read before any is added.
      modules = (test_case[:modules] || []).each_with_index.map { |spec, index| module_of.call(spec, index) }
      f = Featurevisor.create_featurevisor(
        datafile: fixture[:datafile], context: fixture[:context], log_level: "error",
        on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] if diagnostic[:level] == "error" }
      )
      modules.each { |mod| expect(f.add_module(mod)).not_to be_nil }
      keys = test_case[:observeContext] || []
      f.add_module(
        name: "recorder",
        after_evaluation: lambda { |evaluation, _options|
          after_evaluation << { type: evaluation[:type], key: evaluation[:key] }
          evaluation
        },
        observe_evaluation: ->(evaluation, options) { observations << observed.call(evaluation, options, keys) }
      )
      api = nil
      f.add_module(name: "package", setup: ->(module_api) { api = module_api })

      test_case[:calls].each_with_index do |call, index|
        method = call[:method].to_sym
        value = case method
                when :setDatafile
                  f.set_datafile(fixture[:datafile].merge(revision: call[:revision]), true)
                  next
                when :evaluate
                  entry = call[:entry]
                  evaluation = api[:evaluate].call({ type: entry[:type], key: entry[:key] }) { |scope| answer.call(entry, scope) }
                  result = { type: evaluation[:type], key: evaluation[:key], reason: evaluation[:reason] }
                  result[:details] = evaluation[:details] unless evaluation[:reason] == "error"
                  result
                when :read
                  entry = call[:entry]
                  api[:read].call({ type: entry[:type], key: entry[:key] }) { |scope| scope.match_conditions(entry[:conditions]) }
                else
                  raise ArgumentError, "Unknown method #{method}" unless methods.key?(method)

                  target = call[:child] ? f.spawn(call[:child]) : f
                  args = call[:args] || []
                  # A getter's options come after its keys and its context, an empty one when args give none.
                  if call[:options]
                    getter_options = call[:options].to_h { |name, option| [name.to_s.gsub(/([A-Z])/) { "_#{$1.downcase}" }.to_sym, option] }
                    args = args.select { |arg| arg.is_a?(String) } + [args.find { |arg| arg.is_a?(Hash) } || {}, getter_options]
                  end
                  target.public_send(methods[method], *args)
                end
        expect(value).to eq(call[:value]), "call #{index}" if call.key?(:value)
      end

      expect(observations).to eq(test_case[:observations])
      expect(after_evaluation).to eq(test_case[:afterEvaluation]) if test_case.key?(:afterEvaluation)
      expect(diagnostics).to eq(test_case[:diagnostics] || [])
      f.close
    end
  end

  it "refuses a module behaviour it does not know, before adding any module" do
    expect { module_of.call({ beforeEvaluation: { sleep: 1 } }, 0) }.to raise_error(ArgumentError, /Unknown beforeEvaluation part/)
    expect { module_of.call({ setup: {} }, 0) }.to raise_error(ArgumentError, /Unknown module phase/)
  end
end
