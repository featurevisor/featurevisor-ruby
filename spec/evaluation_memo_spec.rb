# frozen_string_literal: true

require "date"
require "featurevisor"

# The session's memo of dependency reads: a dependency read twice in one evaluation is
# evaluated, and so seen by modules, once, whatever the context holds, and again only when
# the context changed, in ways eql? alone would not tell too.
RSpec.describe "The evaluation memo" do
  datafile = {
    schemaVersion: "4", revision: "1", segments: {},
    features: { paid: { hash: "f1", bucketBy: "userId", traffic: [{ key: "everyone", conditions: "*", percentage: 100_000 }] } },
    variables: {}
  }

  define_method(:setup) do |modules = []|
    api = nil
    f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "fatal", context: { userId: "user-1" })
    modules.each { |mod| f.add_module(mod) }
    f.add_module(name: "@featurevisor/test", setup: ->(module_api) { api = module_api })
    [f, api]
  end

  def observer(seen)
    { name: "audit", observe_evaluation: ->(evaluation, options) { seen << [evaluation[:type], evaluation[:key], evaluation[:reason], options[:source]] } }
  end

  it "observes a dependency read twice once, whatever numbers, times or keys the context holds" do
    seen = []
    _f, api = setup([observer(seen)])
    contexts = {
      numbers: { score: Float::NAN, limit: Float::INFINITY, floor: -Float::INFINITY, zero: -0.0, positive: 0.0, big: 2**80,
                 ratio: Rational(1, 3) },
      times: { at: Time.utc(2026, 12, 9), offset: Time.new(2026, 12, 9, 1, 0, 0, "+01:00"), day: Date.new(2026, 12, 9),
               moment: DateTime.new(2026, 12, 9, 1, 0, 0, "+01:00") },
      keys: { "text" => 1, symbol: 2, 3 => "number", nested: { "deep" => [1, "two", { three: [3.5, nil, true] }] } },
      frozen: { list: [1, 2, 3].freeze, map: { a: "b" }.freeze, text: "frozen" }.freeze,
      values: { name: :ada, open: Struct.new(:id).new(1), object: Object.new },
      identity: { userId: "user-1" }.compare_by_identity
    }

    contexts.each do |name, context|
      seen.clear
      api[:evaluate].call({ type: "test", key: "first", context: context }) do |scope|
        { reason: "answered", details: { first: scope.match_conditions([{ feature: "paid" }]),
                                         second: scope.match_conditions([{ feature: "paid" }]) } }
      end
      expect(seen.map { |one| one.values_at(0, 1, 3) }).to eq([%w[flag paid dependency], %w[test first application]]), name.to_s
    end
  end

  it "observes a dependency read again when the context changed in a way eql? alone does not tell" do
    changes = {
      "0.0 to -0.0" => [0.0, ->(context) { context[:value] = -0.0 }],
      "a Time's offset, changed in place" => [Time.utc(2026, 12, 9), ->(context) { context[:value].localtime("+02:00") }],
      "a Date to a DateTime at the same moment" => [Date.new(2026, 12, 9), ->(context) { context[:value] = DateTime.new(2026, 12, 9) }],
      "a DateTime to another offset at the same moment" => [DateTime.new(2026, 12, 9, 1, 0, 0, "+01:00"),
                                                            ->(context) { context[:value] = DateTime.new(2026, 12, 9, 0, 0, 0, "+00:00") }],
      "a nested text changed in place" => [{ name: +"ada" }, ->(context) { context[:value][:name] << "!" }],
      "nothing" => [1, ->(_context) {}]
    }
    changes.each do |name, (value, change)|
      reads = 0
      _f, api = setup([{ name: "count", after_evaluation: lambda { |evaluation, _options|
        reads += 1 if evaluation[:key] == "paid"
        evaluation
      } }])
      api[:evaluate].call({ type: "test", key: "first", context: { value: value } }) do |scope|
        scope.match_conditions([{ feature: "paid" }])
        # A test writes into the context in place, which a module must never do, to show the memo sees it.
        change.call(scope.context)
        scope.match_conditions([{ feature: "paid" }])
        { reason: "answered" }
      end
      expect(reads).to eq(name == "nothing" ? 1 : 2), name
    end
  end

  it "copies a context once per evaluation however many dependencies it reads, and a list of integers as one" do
    copies = 0
    session_class = Featurevisor::EvaluationSession
    allow_any_instance_of(session_class).to receive(:copy).and_wrap_original do |original, *args|
      copies += 1 if args[3].zero?
      original.call(*args)
    end
    _f, api = setup

    api[:evaluate].call({ type: "test", key: "first", context: { list: (1..4000).to_a } }) do |scope|
      3.times { scope.match_conditions([{ feature: "paid" }]) }
      { reason: "answered" }
    end

    expect(copies).to eq(1)
  end

  it "tells a rational from the integer it equals, and sees a text in a list of texts changed in place" do
    changes = {
      "a Rational swapped for the Integer it equals" => [{ value: Rational(1, 1) }, ->(context) { context[:value] = 1 }],
      "a text in a list of texts changed in place" => [{ tags: [+"a", "b".freeze] }, ->(context) { context[:tags][0] << "!" }],
      "a frozen text in a list of texts swapped" => [{ tags: ["a".freeze, "b".freeze] }, ->(context) { context[:tags][1] = "c" }],
      "a float in a list of floats swapped for -0.0" => [{ scores: [1.5, 0.0] }, ->(context) { context[:scores][1] = -0.0 }],
      "a value in a hash of many changed in place" => [{ map: (1..50).to_h { |index| ["k#{index}", +"v#{index}"] } },
                                                       ->(context) { context[:map]["k7"] << "!" }]
    }
    changes.each do |name, (context, change)|
      reads = 0
      _f, api = setup([{ name: "count", after_evaluation: lambda { |evaluation, _options|
        reads += 1 if evaluation[:key] == "paid"
        evaluation
      } }])
      api[:evaluate].call({ type: "test", key: "first", context: context }) do |scope|
        scope.match_conditions([{ feature: "paid" }])
        # A test writes into the context in place, which a module must never do, to show the memo sees it.
        change.call(scope.context)
        scope.match_conditions([{ feature: "paid" }])
        { reason: "answered" }
      end
      expect(reads).to eq(2), name
    end
  end

  it "remembers a context of up to 10,000 values, and gives up on a larger one by its sizes, before walking it" do
    [[{ list: (1..9_990).to_a }, 1], [{ list: (1..10_000).to_a }, 2], [{ lists: [[1] * 6_000, ["a"] * 6_000] }, 2]].each do |context, expected|
      reads = 0
      walked = 0
      allow_any_instance_of(Featurevisor::EvaluationSession).to receive(:copy).and_wrap_original do |original, *args|
        walked += 1
        original.call(*args)
      end
      _f, api = setup([{ name: "count", after_evaluation: lambda { |evaluation, _options|
        reads += 1 if evaluation[:key] == "paid"
        evaluation
      } }])

      first = nil
      api[:evaluate].call({ type: "test", key: "first", context: context }) do |scope|
        scope.match_conditions([{ feature: "paid" }])
        first = walked
        scope.match_conditions([{ feature: "paid" }])
        { reason: "answered" }
      end

      expect(reads).to eq(expected)
      # A context over the bound is not walked past it, a list of 6,000 items not at all,
      # nor walked again for the session's later reads.
      expect(first).to be < 10
      expect(walked).to eq(first) if expected == 2
    end
  end
end
