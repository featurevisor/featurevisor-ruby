# frozen_string_literal: true

require "json"
require "featurevisor"

# A comparison reading its other side through valueFrom: an attribute, a global
# variable or a feature's variable, with the safe rule for a missing side.
RSpec.describe "valueFrom" do
  def rule(conditions, key = "subject")
    { key: key, conditions: conditions, percentage: 100_000 }
  end

  def datafile(subject_conditions, segments: {}, features: {})
    {
      schemaVersion: "4", revision: "1", segments: segments,
      features: {
        subject: { bucketBy: "userId", traffic: [rule(subject_conditions), rule("*", "fallback").merge(percentage: 0)] },
        # Off for everyone, and its variable has no disabledValue, so it has no value.
        off: { bucketBy: "userId", variablesSchema: { limit: { type: "integer", defaultValue: 10 } },
               traffic: [{ key: "nobody", conditions: "*", percentage: 0 }] },
        shipping: { bucketBy: "userId", variablesSchema: {
          threshold: { type: "integer", defaultValue: 5000 },
          markets: { type: "object", defaultValue: { nl: { minimum: 2500 } } }
        }, traffic: [{ key: "all", conditions: "*", percentage: 100_000 }] }
      }.merge(features),
      variables: {
        limit: { type: "integer", defaultValue: 4000 },
        # Its conditions never match and it has no disabledValue, so it has no value.
        unset: { type: "integer", defaultValue: 1, conditions: [{ attribute: "never", operator: "exists" }] }
      }
    }
  end

  # An instance whose module records every evaluation it sees, and its diagnostics.
  def counting(source)
    reads = []
    diagnostics = []
    f = Featurevisor.create_featurevisor(datafile: source, log_level: "warn",
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
    f.add_module(name: "count", before_evaluation: lambda { |options|
      reads << [options[:type], options[:feature_key], options[:variable_key], options[:dependency_of]]
      options
    })
    [f, reads, diagnostics]
  end

  def variable_reads(reads, key)
    reads.select { |read| read[0] == "variable" && read[2] == key }
  end

  it "evaluates a variable with no value once per request" do
    [{ feature: "off", variable: "limit" }, { variable: "unset" }].each do |source|
      conditions = { or: [
        { attribute: "total", operator: "lessThan", valueFrom: source },
        { attribute: "total", operator: "notEquals", valueFrom: source }
      ] }
      f, reads, diagnostics = counting(datafile(conditions))
      # No value is a missing other side: lessThan does not match, notEquals does.
      expect(f.evaluate_flag("subject", { userId: "user-1", total: 5 })[:rule_key]).to eq("subject")
      expect(variable_reads(reads, source[:variable]).length).to eq(1), source.inspect
      expect(diagnostics).to eq([])
    end
  end

  it "reads nothing on the other side when the left side is missing" do
    f, reads, = counting(datafile([{ attribute: "total", operator: "notEquals", valueFrom: { variable: "limit" } }]))
    expect(f.evaluate_flag("subject", { userId: "user-1" })[:rule_key]).to eq("fallback")
    expect(variable_reads(reads, "limit")).to eq([])
    expect(f.evaluate_flag("subject", { userId: "user-1", total: 1 })[:rule_key]).to eq("subject")
    expect(variable_reads(reads, "limit")).to eq([["variable", nil, "limit", { type: "flag", feature_key: "subject" }]])
  end

  it "reads a feature's variable as a dependency, with its path and sticky values" do
    conditions = [{ attribute: "total", operator: "greaterThanOrEquals",
                    valueFrom: { feature: "shipping", variable: "markets", path: %w[nl minimum] } }]
    f, reads, = counting(datafile(conditions))
    expect(f.is_enabled("subject", { userId: "user-1", total: 2500 })).to be(true)
    expect(f.is_enabled("subject", { userId: "user-1", total: 2499 })).to be(false)
    expect(reads).to include(["variable", "shipping", "markets", { type: "flag", feature_key: "subject" }])
    expect(f.is_enabled("subject", { userId: "user-1", total: 10 })).to be(false)
    f.set_sticky_features({ shipping: { enabled: true, variables: { markets: { nl: { minimum: 5 } } } } })
    expect(f.is_enabled("subject", { userId: "user-1", total: 10 })).to be(true)
  end

  it "never compares an operator that takes no value, or a pattern, with a read" do
    %w[exists notExists isNull notNull empty notEmpty matches notMatches].each do |operator|
      [{ attribute: "other" }, { variable: "limit" }].each do |source|
        f, = counting(datafile([{ attribute: "value", operator: operator, valueFrom: source }]))
        expect(f.is_enabled("subject", { userId: "user-1", value: "", other: "x" })).to be(false), operator
        expect(f.is_enabled("subject", { userId: "user-1", value: nil, other: nil })).to be(false), operator
        expect(f.is_enabled("subject", { userId: "user-1" })).to be(false), operator
      end
    end
  end

  it "keeps a literal reading a variable with no value as null" do
    [nil, []].each do |path|
      leaf = { feature: "off", variable: "limit", operator: "isNull" }
      leaf[:path] = path unless path.nil?
      f, = counting(datafile([leaf]))
      expect(f.is_enabled("subject", { userId: "user-1" })).to be(true), path.inspect
    end
    # Through a path that reads nothing, it is missing, as before.
    f, = counting(datafile([{ feature: "off", variable: "limit", path: ["a"], operator: "notExists" }]))
    expect(f.is_enabled("subject", { userId: "user-1" })).to be(true)
  end

  it "fails the evaluation, not the datafile, for a path written as text" do
    conditions = [{ attribute: "total", operator: "lessThan", valueFrom: { variable: "limit", path: "a.b" } }]
    f, _reads, diagnostics = counting(datafile(conditions))
    expect(f.get_revision).to eq("1")
    expect(f.evaluate_flag("subject", { userId: "user-1", total: 1 })[:reason]).to eq("error")
    expect(diagnostics.map { |diagnostic| diagnostic[:code] }).to eq(["evaluation_error"])
  end

  it "keeps two attributes on the attribute fast path" do
    segments = {
      abroad: { conditions: [{ attribute: "shipping", operator: "notEquals", valueFrom: { attribute: "address.country" } }] },
      express: { conditions: [{ attribute: "total", operator: "greaterThanOrEquals", valueFrom: { variable: "limit" } }] }
    }
    f, reads, = counting(datafile({ or: %w[abroad express] }, segments: segments))
    provider = f.instance_variable_get(:@datafile)
    expect(provider.attribute_only_conditions?(provider.get_segment("abroad")[:conditions])).to be(true)
    expect(provider.attribute_only_conditions?(provider.get_segment("express")[:conditions])).to be(false)
    expect(f.is_enabled("subject", { userId: "user-1", shipping: "nl", address: { country: "de" } })).to be(true)
    expect(variable_reads(reads, "limit")).to eq([])
    expect(f.is_enabled("subject", { userId: "user-1", shipping: "nl", address: { country: "nl" }, total: 4000 })).to be(true)
    # A segment adds no frame, so the variable is read for the feature using it.
    expect(variable_reads(reads, "limit")).to eq([["variable", nil, "limit", { type: "flag", feature_key: "subject" }]])
  end

  it "compares a variable on the left with an attribute" do
    f, = counting(datafile([{ variable: "limit", operator: "lessThanOrEquals", valueFrom: { attribute: "total" } }]))
    expect(f.is_enabled("subject", { userId: "user-1", total: 4000 })).to be(true)
    expect(f.is_enabled("subject", { userId: "user-1", total: 3999 })).to be(false)
    expect(f.is_enabled("subject", { userId: "user-1" })).to be(false)
  end

  it "reads two attributes in the module's matchers" do
    get_regex = ->(_pattern, _flags) {}
    leaf = { attribute: "a", operator: "equals", valueFrom: { attribute: "b.c" } }
    expect(Featurevisor::Conditions.condition_is_matched(leaf, { a: 1, b: { c: 1 } }, get_regex)).to be(true)
    expect(Featurevisor::Conditions.condition_is_matched(leaf, { b: { c: 1 } }, get_regex)).to be(false)
    expect(Featurevisor::Conditions.condition_is_matched(leaf.merge(valueFrom: { variable: "v" }), { a: 1 }, get_regex)).to be(false)
    missing = Featurevisor::Conditions.missing_value
    expect(Featurevisor::Conditions.send(:reads_are_matched, 1, missing, "notEquals")).to be(true)
    expect(Featurevisor::Conditions.send(:reads_are_matched, missing, 1, "notEquals")).to be(false)
    expect(Featurevisor::Conditions.send(:reads_are_matched, 1, 1, 5)).to be(false)
  end

  it "reads the other side in a schema 2 datafile, normalized on loading" do
    source = {
      schemaVersion: "2", revision: "1",
      segments: {
        abroad: { conditions: JSON.generate([{ attribute: "shipping", operator: "notEquals", valueFrom: { attribute: "billing" } }]) },
        large: { conditions: JSON.generate([{ attribute: "total", operator: "greaterThanOrEquals",
                                              valueFrom: { feature: "shipping", variable: "threshold" } }]) }
      },
      features: {
        shipping: { bucketBy: "userId", variablesSchema: { threshold: { type: "integer", defaultValue: 5000 } },
                    traffic: [{ key: "all", segments: "*", percentage: 100_000 }] },
        subject: { bucketBy: "userId", traffic: [{ key: "subject", segments: JSON.generate(%w[abroad large]), percentage: 100_000 }],
                   force: [{ conditions: JSON.generate([{ attribute: "total", operator: "lessThan", valueFrom: { variable: "limit" } }]),
                             enabled: false }] }
      },
      variables: { limit: { type: "integer", defaultValue: 10 } }
    }
    f, reads, diagnostics = counting(source)
    expect(f.is_enabled("subject", { userId: "user-1", shipping: "de", billing: "nl", total: 6000 })).to be(true)
    expect(f.is_enabled("subject", { userId: "user-1", shipping: "nl", billing: "nl", total: 6000 })).to be(false)
    expect(f.is_enabled("subject", { userId: "user-1", shipping: "de", billing: "nl", total: 4000 })).to be(false)
    # The force entry reads the global variable, and turns the flag off below it.
    expect(f.evaluate_flag("subject", { userId: "user-1", shipping: "de", total: 5 })[:reason]).to eq("forced")
    expect(reads).to include(["variable", "shipping", "threshold", { type: "flag", feature_key: "subject" }])
    expect(diagnostics).to eq([])
  end
end
