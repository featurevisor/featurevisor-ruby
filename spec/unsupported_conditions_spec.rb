# frozen_string_literal: true

require "json"
require "featurevisor"

# Conditions this SDK does not know fail closed: the whole block they are in does
# not match, through not groups and segment references too, with one
# condition_unsupported warning per definition and load.
RSpec.describe "conditions this SDK does not know" do
  def unknown_operator
    { attribute: "country", operator: "equalsIgnoringCase", value: "NL" }
  end

  def dutch
    { attribute: "country", operator: "equals", value: "nl" }
  end

  let(:supported) { Featurevisor.const_get(:Supported) }

  def flag(rule, extra = {})
    { bucketBy: "userId", traffic: [
      { key: "subject", conditions: rule, percentage: 100_000 },
      { key: "fallback", conditions: "*", percentage: 0 }
    ] }.merge(extra)
  end

  def instance(datafile, level = "warn")
    diagnostics = []
    f = Featurevisor.create_featurevisor(datafile: datafile, log_level: level,
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
    [f, diagnostics]
  end

  def codes(diagnostics)
    diagnostics.map { |diagnostic| diagnostic[:code] }
  end

  describe "the check" do
    it "knows every shape the SDK reads" do
      [
        "*", "dutch", nil, 5, true, [], { and: [] },
        dutch,
        { attribute: "email", operator: "matches", value: "^a", regexFlags: "i" },
        { attribute: "total", operator: "lessThan", valueFrom: { attribute: "limit" } },
        { variable: "limit", operator: "exists" },
        { variable: "v", feature: "f", path: ["a", 0], operator: "equals", value: 1 },
        { attribute: "total", operator: "lessThan", valueFrom: { variable: "limit", path: ["a"] } },
        { attribute: "total", operator: "lessThan", valueFrom: { feature: "f", variable: "v", path: [] } },
        { feature: "f" }, { feature: "f", enabled: false, variation: "b" },
        { not: [{ or: [dutch, "dutch", { and: [{ feature: "f" }] }] }] },
        # An operator that is not text is answered as before, never matching.
        { attribute: "country", operator: 5, value: "nl" }
      ].each do |conditions|
        expect(supported.find_unsupported_condition(conditions)).to be_nil, conditions.inspect
      end
    end

    it "names the first construct it does not know" do
      [
        [unknown_operator, "operator equalsIgnoringCase"],
        [{ session: "pages", operator: "greaterThan", value: 3 }, "comparison session,operator,value"],
        [dutch.merge(caseInsensitive: true), "key caseInsensitive"],
        # A comparison is found before a group, so the group's key is the one named.
        [{ and: [dutch], attribute: "x" }, "key and"],
        [{ and: [dutch], or: [dutch] }, "key or"],
        [{ not: [dutch], and: [] }, "key not"],
        [{ feature: "f", operator: "equals" }, "key operator"],
        [{ feature: "f", valueFrom: { attribute: "x" } }, "key valueFrom"],
        [dutch.merge(valueFrom: { session: "x" }), "valueFrom session"],
        [dutch.merge(valueFrom: { attribute: "x", path: ["a"] }), "valueFrom attribute,path"],
        [dutch.merge(valueFrom: { variable: "v", scale: 2 }), "valueFrom variable,scale"],
        # A feature's source always names its variable, as text.
        [dutch.merge(valueFrom: { feature: "f" }), "valueFrom feature"],
        [dutch.merge(valueFrom: { feature: "f", variable: 1 }), "valueFrom feature,variable"],
        [dutch.merge(valueFrom: { attribute: 5 }), "valueFrom attribute"],
        [dutch.merge(valueFrom: nil), "valueFrom "],
        [dutch.merge(valueFrom: "country"), "valueFrom "],
        [[dutch, { not: [unknown_operator] }], "operator equalsIgnoringCase"],
        # A reader's key is unknown without that reader.
        [{ input: "a", operator: "equals", value: 1 }, "comparison input,operator,value"]
      ].each do |conditions, construct|
        expect(supported.find_unsupported_condition(conditions)).to eq(construct), conditions.inspect
      end
    end

    it "answers in a list, where the common leaf has a fast path, as for the leaf alone" do
      readers = { input: ->(_path) { 1 } }
      leaves = [nil, 5, true, "equals", "in", "exists", "equalsIgnoringCase", "", :equals].flat_map do |operator|
        [{ attribute: "country", operator: operator, value: "nl" },
         { attribute: "country", value: "nl", operator: operator },
         { attribute: "country", operator: operator, extra: "nl" },
         { attribute: "country", operator: operator },
         { attribute: "country", operator: operator, value: "nl", regexFlags: "i" },
         { attribute: 5, operator: operator, value: nil },
         { variable: "v", operator: operator, value: "nl" },
         { input: "a", operator: operator, value: "nl" }]
      end
      leaves += [{ attribute: "country" }, { operator: "equals" }, { and: [] }, { or: "dutch" }, { not: nil }, {},
                 Hash.new([]).merge(and: [dutch]), Hash.new("equals").merge(attribute: "country"),
                 { attribute: "country", value: "nl", valueFrom: { attribute: "x" } }, { attribute: "country", value: "nl", extra: 1 },
                 { attribute: "country", extra: 1, value: "nl" }, { extra: 1, value: "nl", operator: "equals" },
                 Hash.new("equals").merge(attribute: "country", value: "nl", extra: 1)]
      leaves.each do |leaf|
        [nil, readers].each do |given|
          alone = supported.find_unsupported_condition(leaf, given)
          expect(supported.find_unsupported_condition([leaf], given)).to eq(alone), leaf.inspect
          expect(supported.find_unsupported_condition(["dutch", leaf], given)).to eq(alone), leaf.inspect
          expect(supported.find_unsupported_condition({ or: [leaf] }, given)).to eq(alone), leaf.inspect
          # A group alone in its hash, in a list too, where it has a fast path of its own.
          expect(supported.find_unsupported_condition([{ or: [leaf] }], given)).to eq(alone), leaf.inspect
          expect(supported.find_unsupported_condition([{ not: [{ and: [leaf, "dutch"] }] }], given)).to eq(alone), leaf.inspect
          expect(supported.find_unsupported_condition([{ and: leaf }], given)).to eq(supported.find_unsupported_condition({ and: leaf }, given))
          # A group with one key has nothing beside it, one with two has.
          expect(supported.find_unsupported_condition({ or: [leaf], extra: 1 }, given)).to eq("key extra")
        end
      end
      expect(leaves.map { |leaf| supported.find_unsupported_condition(leaf) }.uniq.length).to be > 5
    end

    it "knows the keys of the readers it is given" do
      readers = { input: ->(_path) { Featurevisor::Conditions.missing_value } }
      expect(supported.find_unsupported_condition({ input: "a", operator: "equals", valueFrom: { input: "b" } }, readers)).to be_nil
      expect(supported.find_unsupported_condition({ attribute: "a", operator: "equals", valueFrom: { input: "b" } }, readers)).to be_nil
      expect(supported.find_unsupported_condition({ input: "a", operator: "lessThan", valueFrom: { variable: "v" } }, readers)).to be_nil
      expect(supported.find_unsupported_condition({ input: "a", path: ["x"], operator: "equals" }, readers)).to eq("key path")
      expect(supported.find_unsupported_condition({ input: "a", operator: "equals", valueFrom: { input: "b", path: [] } }, readers))
        .to eq("valueFrom input,path")
      expect(supported.find_unsupported_condition({ input: "a", operator: "equals", valueFrom: { input: 1 } }, readers))
        .to eq("valueFrom input")
    end
  end

  describe "in definitions" do
    it "tells JSON text from a segment key by its first byte as lstrip and a pattern did" do
      definition = Featurevisor::Normalize.const_get(:Definition).new(:segment, :s, false)
      answer = lambda do |text|
        slow = begin
          text.lstrip.match?(/\A[\{\[\"]/)
        rescue StandardError => error
          error.class
        end
        quick = begin
          definition.send(:json_text?, text)
        rescue StandardError => error
          error.class
        end
        [slow, quick]
      end
      texts = ["", "dutch", "*", "{}", "[1]", "\"dutch\"", " {", "\t[", "\n\"x\"", "\0{", "\v{", " {", "é{",
               "~{", "\x7F{", "ab\xFF", "\xFF{", " \xFF{", "{\xFF", "{".b, "\xFF{".b, " {".encode("UTF-16LE"),
               "dutch".encode("UTF-16BE"), "{".encode("ISO-8859-1"), "{".encode("Windows-1252")]
      texts += (0..255).flat_map { |byte| [byte.chr, byte.chr + "{", byte.chr.b + "[", byte.chr.force_encoding("UTF-8") + "\""] }
      texts.each do |text|
        slow, quick = answer.call(text)
        expect(quick).to eq(slow), text.inspect
      end
      expect(texts.map { |text| answer.call(text)[0] }.uniq).to include(true, false, ArgumentError)
    end

    def datafile(features, schema = "4")
      {
        schemaVersion: schema, revision: "1", featurevisorVersion: "4.99.0",
        segments: { future: { conditions: JSON.generate([unknown_operator]) }, dutch: { conditions: [dutch] } },
        features: features, variables: {}
      }
    end

    let(:context) { { country: "nl", userId: "user-1" } }

    it "reports once per definition on first read, and again after a new datafile" do
      source = datafile(subject: flag([unknown_operator, dutch.merge(z: 1)]))
      f, diagnostics = instance(source)
      expect(diagnostics).to eq([])
      3.times { expect(f.is_enabled("subject", context)).to be(false) }
      expect(diagnostics).to eq([{
        level: "warn", code: "condition_unsupported",
        message: "Conditions with operator equalsIgnoringCase are newer than this SDK, so they do not match",
        details: { entityType: "feature", entityKey: "subject", construct: "operator equalsIgnoringCase",
                   featurevisorVersion: "4.99.0" }
      }])
      f.set_datafile(source.merge(revision: "2"))
      expect(f.is_enabled("subject", context)).to be(false)
      expect(codes(diagnostics)).to eq(["condition_unsupported"] * 2)
    end

    %w[4 2].each do |schema|
      it "keeps a retained definition's report through a partial update of schema #{schema}" do
        partial = lambda do |revision, features|
          { schemaVersion: schema, revision: revision, featurevisorVersion: "4.99.0", segments: {}, features: features }
        end
        f, diagnostics = instance(partial.call("1", subject: flag([unknown_operator]), other: flag([dutch])))
        expect(f.is_enabled("subject", context)).to be(false)
        expect(codes(diagnostics)).to eq(["condition_unsupported"])
        # Another definition merged in leaves this one as it was read, so it says nothing again.
        expect(f.set_datafile(partial.call("2", other: flag([dutch])))).to be(true)
        expect(f.is_enabled("subject", context)).to be(false)
        expect(f.is_enabled("other", context)).to be(true)
        expect(codes(diagnostics)).to eq(["condition_unsupported"])
        # Replacing it in a partial update lets it report again.
        expect(f.set_datafile(partial.call("3", subject: flag([unknown_operator.merge(value: "BE")])))).to be(true)
        expect(f.is_enabled("subject", context)).to be(false)
        expect(codes(diagnostics)).to eq(["condition_unsupported"] * 2)
      end
    end

    it "checks schema 2 on loading" do
      source = datafile({ subject: flag(JSON.generate([unknown_operator])) }, "2")
      source[:features][:subject][:traffic][0][:segments] = "*"
      f, diagnostics = instance(source)
      expect(diagnostics.map { |item| [item[:code], item[:details][:entityType], item[:details][:entityKey]] })
        .to eq([%w[condition_unsupported feature subject], %w[condition_unsupported segment future]])
      expect(f.is_enabled("subject", context)).to be(false)
      expect(diagnostics.length).to eq(2)
    end

    it "leaves the release out of the details when the datafile has none" do
      source = datafile(subject: flag([unknown_operator]))
      source.delete(:featurevisorVersion)
      f, diagnostics = instance(source)
      f.is_enabled("subject", context)
      expect(diagnostics.first[:details]).not_to have_key(:featurevisorVersion)
    end

    it "cannot be turned into a match by not or a segment reference" do
      f, diagnostics = instance(datafile(
        under_not: flag({ not: [unknown_operator] }),
        segment: flag("future"),
        segment_under_not: flag({ not: ["future"] }),
        segment_in_or: flag({ or: ["future", "dutch"] }),
        known: flag({ not: ["dutch"] })
      ))
      german = { country: "de", userId: "user-1" }
      %w[under_not segment segment_under_not segment_in_or].each do |key|
        evaluation = f.evaluate_flag(key, german)
        expect([evaluation[:enabled], evaluation[:rule_key]]).to eq([false, "fallback"]), key
      end
      expect(f.is_enabled("known", german)).to be(true)
      expect(diagnostics.map { |item| item[:details][:entityKey] }.sort).to eq(%w[future under_not])
    end

    it "fails root conditions, force entries and overrides alone" do
      root = flag("*", conditions: [dutch.merge(unknown: 1)])
      forced = flag("*", force: [{ conditions: [unknown_operator], enabled: false }, { conditions: [dutch], variation: "b" }],
                         variations: [{ value: "a" }, { value: "b" }])
      forced[:traffic][0][:allocation] = [{ variation: "a", range: [0, 100_000] }]
      overridden = flag("*", variablesSchema: { label: { type: "string", defaultValue: "default" } })
      overridden[:traffic][0][:variableOverrides] = { label: [
        { conditions: [unknown_operator], value: "future" }, { conditions: [dutch], value: "dutch" }
      ] }
      source = datafile(root: root, forced: forced, overridden: overridden)
      source[:variables] = { global: { type: "string", defaultValue: "default", overrides: [
        { conditions: [unknown_operator], value: "future" }, { conditions: [dutch], value: "dutch" }
      ] } }
      f, diagnostics = instance(source)
      expect(f.evaluate_flag("root", context)[:reason]).to eq("conditions_unmet")
      expect(f.get_variation("forced", context)).to eq("b")
      expect(f.get_variable("overridden", "label", context)).to eq("dutch")
      expect(f.get_variable("global", context)).to eq("dutch")
      expect(diagnostics.map { |item| [item[:details][:entityType], item[:details][:entityKey]] })
        .to eq([%w[feature root], %w[feature forced], %w[feature overridden], %w[variable global]])
    end

    it "fails a variable comparison with a key it does not list" do
      source = datafile(subject: flag([{ variable: "limit", operator: "equals", value: 1, scale: 2 }]))
      source[:variables] = { limit: { type: "integer", defaultValue: 1 } }
      f, diagnostics = instance(source)
      expect(f.is_enabled("subject", context)).to be(false)
      expect(diagnostics.first[:details][:construct]).to eq("key scale")
    end
  end
end
