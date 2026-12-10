# frozen_string_literal: true

require "date"
require "json"
require "weakref"
require "featurevisor"

# The evaluation contract: four phases for every evaluation, observe_evaluation with
# its source, key on every evaluation, and the module API's evaluate and read. What
# conformance/sdk-observations.json does not hold.
RSpec.describe "The evaluation contract" do
  everyone = { key: "everyone", conditions: "*", percentage: 100_000 }

  define_method(:datafile) do |revision = "1"|
    {
      schemaVersion: "4", revision: revision, segments: {},
      features: {
        paid: { hash: "f1", bucketBy: "userId", traffic: [everyone] },
        plain: { hash: "f2", bucketBy: "userId", variations: [{ value: "control" }, { value: "treatment" }],
                 variablesSchema: { limit: { type: "integer", defaultValue: 5 } },
                 traffic: [everyone.merge(allocation: [{ variation: "treatment", range: [0, 100_000] }])] },
        checkout: { hash: "f3", bucketBy: "userId",
                    traffic: [{ key: "paying", conditions: [{ feature: "paid" }], percentage: 100_000 }] },
        beta: { hash: "f4", bucketBy: "userId",
                traffic: [{ key: "light", conditions: [{ variable: "theme", operator: "equals", value: "light" }], percentage: 100_000 }] },
        loop: { hash: "f5", bucketBy: "userId",
                traffic: [{ key: "self", conditions: [{ feature: "loop" }], percentage: 100_000 }] }
      },
      variables: { theme: { type: "string", defaultValue: "light" } },
      tests: { first: { value: revision } }
    }
  end

  def observer(seen, extra = {})
    {
      name: "audit",
      observe_evaluation: lambda { |evaluation, options|
        seen << [evaluation[:type], evaluation[:key], evaluation[:reason], options[:source]]
      }
    }.merge(extra)
  end

  # An instance with the modules given, then a module that reaches the module API.
  def setup(modules = [], context: { userId: "user-1", user: { country: "nl" } })
    api = nil
    diagnostics = []
    f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "error", context: context,
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic[:code] })
    modules.each { |mod| f.add_module(mod) }
    f.add_module(name: "@featurevisor/test", setup: ->(module_api) { api = module_api })
    [f, api, diagnostics]
  end

  describe "observe_evaluation" do
    it "sees every application read once, with its key, type, reason and the context after every before_evaluation" do
      seen = []
      regions = []
      f, = setup([observer(seen,
                           before_evaluation: ->(options) { options.merge(context: options[:context].merge(region: "eu")) },
                           observe_evaluation: lambda { |evaluation, options|
                             seen << [evaluation[:type], evaluation[:key], evaluation[:reason], options[:source]]
                             regions << options[:context][:region]
                           })])

      expect(f.is_enabled("paid")).to be(true)
      expect(f.get_variation("plain")).to eq("treatment")
      expect(f.get_variable("plain", "limit")).to eq(5)
      expect(f.get_variable("theme")).to eq("light")

      expect(seen).to eq([
                           ["flag", "paid", "rule", "application"],
                           ["variation", "plain", "allocated", "application"],
                           ["variable", "plain", "variable_default", "application"],
                           ["variable", "theme", "variable_default", "application"]
                         ])
      expect(regions).to eq(%w[eu eu eu eu])
    end

    it "sees dependencies as their own evaluations, before the one that asked for them" do
      seen = []
      f, = setup([observer(seen)])

      expect(f.is_enabled("checkout")).to be(true)
      expect(f.is_enabled("beta")).to be(true)

      expect(seen).to eq([
                           ["flag", "paid", "rule", "dependency"],
                           ["flag", "checkout", "rule", "application"],
                           ["variable", "theme", "variable_default", "dependency"],
                           ["flag", "beta", "rule", "application"]
                         ])
    end

    it "sees get_feature_evaluations and get_variable_evaluations as bulk, a child's included, and a child's reads as application" do
      seen = []
      f, = setup([observer(seen)])

      f.get_feature_evaluations({}, ["paid"])
      f.get_variable_evaluations({}, ["theme"])
      f.spawn(userId: "user-2").is_enabled("paid")
      f.spawn(userId: "user-2").get_feature_evaluations({}, ["paid"])
      f.spawn(userId: "user-2").get_variable_evaluations({}, ["theme"])

      expect(seen.map { |one| one.values_at(0, 1, 3) }).to eq([
                                                                %w[flag paid bulk], %w[variable theme bulk], %w[flag paid application],
                                                                %w[flag paid bulk], %w[variable theme bulk]
                                                              ])
    end

    it "reads the observers when observing begins, so one removed during after_evaluation does not observe" do
      calls = []
      f = nil
      f, = setup([
                   { name: "remover", after_evaluation: lambda { |evaluation, _options|
                     f.remove_module("removed")
                     evaluation
                   } },
                   { name: "removed", close: -> { calls << "close" }, observe_evaluation: ->(_evaluation, _options) { calls << "observe" } }
                 ])

      f.is_enabled("paid")

      expect(calls).to eq(["close"])
    end

    it "sees what an observer reads during a bulk read as application, since the bulk getter did not ask for it" do
      seen = []
      reading = false
      f = nil
      f, = setup([{ name: "reader", observe_evaluation: lambda { |evaluation, options|
        seen << "#{evaluation[:type]} #{evaluation[:key]} #{options[:source]}"
        next if reading

        reading = true
        f.is_enabled("paid")
        reading = false
      } }])

      f.get_feature_evaluations({}, ["paid"])

      expect(seen).to eq(["flag paid bulk", "flag paid application"])
    end

    it "sees a read on another thread during a bulk read as that thread's own, application" do
      seen = Queue.new
      started = false
      f = nil
      f, = setup([{ name: "threads", observe_evaluation: lambda { |evaluation, options|
        seen << [evaluation[:key], options[:source], Thread.current == Thread.main ? "main" : "other"]
        next if started

        started = true
        Thread.new { f.is_enabled("checkout") }.join
      } }])

      f.get_feature_evaluations({}, ["paid"])

      records = []
      records << seen.pop until seen.empty?
      expect(records).to eq([%w[paid bulk main], %w[paid dependency other], %w[checkout application other]])
    end

    it "sees what after_evaluation returned, and errors, which after_evaluation never gets" do
      after = []
      seen = []
      f, = setup([{
                   name: "kill switch",
                   before_evaluation: lambda { |options|
                     raise "boom" if options[:type] == "flag" && options[:feature_key] == "plain"

                     options
                   },
                   after_evaluation: lambda { |evaluation, _options|
                     after << "#{evaluation[:type]} #{evaluation[:key]}"
                     evaluation[:type] == "flag" ? evaluation.merge(enabled: false) : evaluation
                   },
                   observe_evaluation: ->(evaluation, options) { seen << evaluation.values_at(:type, :key, :reason, :enabled) + [options[:source]] }
                 }])

      expect(f.is_enabled("paid")).to be(false)
      expect(f.is_enabled("plain")).to be(false)

      expect(after).to eq(["flag paid"])
      expect(seen).to eq([["flag", "paid", "rule", false, "application"], ["flag", "plain", "error", nil, "application"]])
    end

    it "ignores what an observer returns, and reports one that raises once per module and revision" do
      seen = []
      f, _api, diagnostics = setup([
                                     { name: "broken", observe_evaluation: lambda { |evaluation, _options|
                                       raise "observer failed" if evaluation[:key] == "paid"

                                       evaluation.merge(enabled: false)
                                     } },
                                     observer(seen)
                                   ])

      expect(f.is_enabled("paid")).to be(true)
      expect(f.is_enabled("paid")).to be(true)
      expect(f.get_variable("theme")).to eq("light")
      # The observers after it still see every evaluation.
      expect(seen.map { |one| one[1] }).to eq(%w[paid paid theme])
      expect(diagnostics.count("module_observer_error")).to eq(1)

      f.set_datafile(datafile("2"), true)
      f.is_enabled("paid")
      expect(diagnostics.count("module_observer_error")).to eq(2)
    end

    it "lets go of a removed module's record of its observer failing" do
      f, _api, diagnostics = setup([{ name: "broken", observe_evaluation: ->(_evaluation, _options) { raise "observer failed" } }])
      provider = -> { f.instance_variable_get(:@datafile) }

      f.is_enabled("paid")
      expect(provider.call.instance_variable_get(:@observer_failures).length).to eq(1)

      f.remove_module("broken")
      expect(provider.call.instance_variable_get(:@observer_failures)).to be_empty
      expect(diagnostics).to eq(["module_observer_error"])
    end

    it "reports a failed observer with its module, the evaluation's type and key and the error, to every subscriber" do
      received = []
      own = []
      f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "error", context: { userId: "user-1" },
                                           on_diagnostic: ->(diagnostic) { received << diagnostic })
      f.add_module(name: "broken", observe_evaluation: ->(_evaluation, _options) { raise NotImplementedError, "not yet" },
                   setup: ->(api) { api[:on_diagnostic].call(->(diagnostic) { own << diagnostic[:code] }, level: "error") })

      expect(f.is_enabled("paid")).to be(true)

      diagnostic = received.find { |one| one[:code] == "module_observer_error" }
      expect(diagnostic).to include(level: "error", moduleName: "broken", details: { type: "flag", key: "paid" })
      expect(diagnostic[:originalError]).to be_a(NotImplementedError)
      expect(own).to eq(["module_observer_error"])
    end

    it "sets key on every evaluation: the feature read, a redirected one included, and a global variable's own" do
      f, = setup([{ name: "redirect", before_evaluation: lambda { |options|
        options[:type] == "flag" && options[:feature_key] == "old" ? options.merge(feature_key: "paid") : options
      } }])

      expect(f.evaluate_flag("paid")[:key]).to eq("paid")
      expect(f.evaluate_flag("old")).to include(key: "paid", feature_key: "paid")
      expect(f.evaluate_variation("plain")[:key]).to eq("plain")
      expect(f.evaluate_variable("plain", "limit")[:key]).to eq("plain")
      expect(f.evaluate_variable("theme")[:key]).to eq("theme")
      expect(f.evaluate_variable("theme")).not_to have_key(:feature_key)
      expect(f.evaluate_flag("missing")).to include(key: "missing", reason: "feature_not_found")
    end

    it "names a failed evaluation by the feature a module redirected to, feature_key included" do
      seen = []
      f, = setup([{ name: "redirect", before_evaluation: ->(options) { options[:feature_key] == "paid" ? options.merge(feature_key: "loop") : options } },
                  observer(seen)])

      expect(f.evaluate_flag("paid")).to include(key: "loop", feature_key: "loop", reason: "error")
      expect(seen).to eq([%w[flag loop error application]])
    end

    it "names an evaluation whose before_evaluation phase failed as asked, a global variable's included" do
      seen = []
      f, = setup([
                   { name: "redirect", before_evaluation: lambda { |options|
                     options.merge(feature_key: options[:feature_key] && "checkout", variable_key: options[:variable_key] && "other")
                   } },
                   { name: "fails", before_evaluation: ->(_options) { raise "module failed" } },
                   observer(seen)
                 ])

      expect(f.evaluate_flag("paid")).to include(key: "paid", feature_key: "paid", reason: "error")
      expect(f.evaluate_variable("theme")).to include(key: "theme", variable_key: "theme", reason: "error")
      expect(seen).to eq([%w[flag paid error application], %w[variable theme error application]])
    end

    it "puts key in the evaluation a debug diagnostic carries" do
      evaluations = []
      f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "debug", context: { userId: "user-1" },
                                           on_diagnostic: lambda { |diagnostic|
                                             next unless diagnostic[:level] == "debug"

                                             # A feature's evaluation sits under evaluation, a global variable's is the details.
                                             evaluations << (diagnostic[:details][:evaluation] || diagnostic[:details])
                                           })

      f.is_enabled("paid")
      f.get_variable("theme")

      expect(evaluations.map { |evaluation| evaluation[:key] }).to eq(%w[paid theme])
    end

    it "keys a new evaluation an after_evaluation returns before anything observes it, never writing into the module's hash" do
      returned = []
      seen = []
      f, = setup([
                   { name: "replace", after_evaluation: lambda { |evaluation, _options|
                     made = evaluation[:type] == "flag" ? { type: "flag", feature_key: evaluation[:feature_key], reason: "rule", enabled: false } : { type: "variable", variable_key: evaluation[:variable_key], reason: "variable_default", variable_value: "dark" }
                     returned << made
                     made
                   } },
                   { name: "watch", observe_evaluation: ->(evaluation, _options) { seen << [evaluation[:type], evaluation.key?(:key), evaluation[:key]] } }
                 ])

      flag = f.evaluate_flag("paid")
      variable = f.evaluate_variable("theme")

      expect(seen).to eq([["flag", true, "paid"], ["variable", true, "theme"]])
      expect(flag).to include(key: "paid", enabled: false)
      expect(variable).to include(key: "theme", variable_value: "dark")
      expect(returned.map { |made| made.key?(:key) }).to eq([false, false])
    end

    it "gives an observer added while evaluating an evaluation with its key" do
      seen = []
      added = false
      f = nil
      f, = setup([{ name: "adder", before_evaluation: lambda { |options|
        if options[:dependency_of] && !added
          added = true
          f.add_module(name: "late", observe_evaluation: ->(evaluation, observed) { seen << [evaluation[:key], observed[:source]] })
        end
        options
      } }])

      expect(f.is_enabled("checkout")).to be(true)

      expect(seen).to eq([%w[paid dependency], %w[checkout application]])
    end

    it "observes a failed before phase with the context the call began with, a getter's, a global variable's and a package's" do
      contexts = []
      f, api = setup([
                       { name: "eu", before_evaluation: ->(options) { options.merge(context: options[:context].merge(region: "eu")) } },
                       { name: "boom", before_evaluation: ->(_options) { raise "module failed" } },
                       { name: "watch", observe_evaluation: ->(evaluation, options) { contexts << [evaluation[:type], evaluation[:reason], options[:context].key?(:region)] } }
                     ])

      f.is_enabled("paid")
      f.get_variable("theme")
      api[:evaluate].call({ type: "test", key: "first" }) { |_scope| { reason: "answered" } }

      expect(contexts).to eq([["flag", "error", false], ["variable", "error", false], ["test", "error", false]])
    end

    it "gives a detailed getter key even when a module returns a frozen evaluation without one" do
      f, = setup([{ name: "replace", after_evaluation: ->(evaluation, _options) { { type: evaluation[:type], feature_key: evaluation[:feature_key], reason: "rule", enabled: true }.freeze } }])

      expect(f.evaluate_flag("paid")).to eq(type: "flag", key: "paid", feature_key: "paid", reason: "rule", enabled: true)
    end
  end

  describe "defaults on failure" do
    it "a failed variation or variable answers the call's default, whatever failed, in the detailed getters too" do
      failing = {
        name: "failing",
        before_evaluation: lambda { |options|
          raise "before failed" if options[:type] == "variable" && !options[:feature_key]

          options
        },
        after_evaluation: lambda { |evaluation, _options|
          raise "after failed" if evaluation[:type] == "variation" || evaluation[:feature_key] == "plain"

          evaluation
        }
      }
      f, _api, diagnostics = setup([failing])

      # after_evaluation fails a feature's variation and variable, before_evaluation a global variable.
      variation = f.evaluate_variation("plain", {}, { default_variation_value: "fallback" })
      expect(variation[:reason]).to eq("error")
      expect(variation[:variation_value]).to eq("fallback")
      expect(f.get_variation("plain", {}, { default_variation_value: "fallback" })).to eq("fallback")
      expect(f.get_variation("plain")).to be_nil

      theme = f.evaluate_variable("theme", {}, { default_variable_value: "dark" })
      expect(theme[:reason]).to eq("error")
      expect(theme[:variable_value]).to eq("dark")
      expect(f.get_variable("theme", {}, { default_variable_value: "dark" })).to eq("dark")
      expect(f.get_variable("theme")).to be_nil

      limit = f.evaluate_variable("plain", "limit", {}, { default_variable_value: 3 })
      expect([limit[:reason], limit[:variable_value]]).to eq(["error", 3])
      expect(f.get_variable("plain", "limit", {}, { default_variable_value: 3 })).to eq(3)
      expect(f.get_variable_integer("plain", "limit", {}, { default_variable_value: 3 })).to eq(3)
      expect(diagnostics.count("evaluation_error")).to eq(9)
    end
  end

  describe "evaluate and read" do
    it "evaluate answers through every phase, with an evaluation built from the callback's answer" do
      calls = []
      seen = []
      _f, api = setup([{
                        name: "phases",
                        before_evaluation: lambda { |options|
                          calls << "before #{options[:type]}"
                          options.merge(context: options[:context].merge(region: "eu"))
                        },
                        after_evaluation: lambda { |evaluation, _options|
                          calls << "after #{evaluation[:type]}"
                          evaluation[:type] == "test" ? evaluation.merge(reason: "answered") : evaluation
                        },
                        observe_evaluation: lambda { |evaluation, options|
                          calls << "observe #{evaluation[:type]}"
                          seen << [evaluation, options]
                        }
                      }])

      evaluation = api[:evaluate].call({ type: "test", key: "first", context: { plan: "pro" } }) do |scope|
        calls << "callback"
        { reason: "answered", details: { value: [scope.context[:region], scope.context[:plan], scope.match_conditions("*")] } }
      end

      expect(evaluation).to eq(type: "test", key: "first", reason: "answered", details: { value: ["eu", "pro", true] })
      expect(calls).to eq(["before test", "callback", "after test", "observe test"])
      expect(seen.length).to eq(1)
      expect(seen[0][0]).to equal(evaluation)
      expect(seen[0][1]).to include(source: "application", context: include(region: "eu", plan: "pro"))
      expect(seen[0][1]).to be_frozen
    end

    it "takes a request and an answer with text keys, and a reason as a symbol" do
      _f, api = setup

      evaluation = api[:evaluate].call({ "type" => "test", "key" => "first" }) { |_scope| { "reason" => :answered, "details" => { "n" => 1 } } }

      expect(evaluation).to eq(type: "test", key: "first", reason: "answered", details: { "n" => 1 })
    end

    it "takes the callback as a block or as a callable" do
      _f, api = setup

      evaluation = api[:evaluate].call({ type: "test", key: "first" }, ->(_scope) { { reason: "answered" } })
      read = api[:read].call({ type: "test", key: "first" }, ->(scope) { scope.match_conditions("*") })

      expect(evaluation).to eq(type: "test", key: "first", reason: "answered")
      expect(read).to be(true)
    end

    it "a failed dependency fails the answer once, even when the callback rescues it" do
      seen = []
      _f, api, diagnostics = setup([observer(seen)])
      later = []

      evaluation = api[:evaluate].call({ type: "test", key: "first" }) do |scope|
        begin
          scope.match_conditions([{ feature: "loop" }])
        rescue StandardError
          # A package that rescues broadly cannot answer in part.
        end
        begin
          scope.match_conditions("*")
        rescue StandardError => e
          later << e.message
        end
        { reason: "answered" }
      end

      expect(evaluation).to include(type: "test", key: "first", reason: "error")
      expect(evaluation[:error]).to be_a(Featurevisor::RequirementCycleError)
      expect(later).to eq([evaluation[:error].message])
      expect(diagnostics.count("evaluation_error")).to eq(1)
      expect(seen).to eq([%w[test first error application]])
    end

    it "an exception in the callback, in before_evaluation or in after_evaluation answers error, observed" do
      seen = []
      fail_in = nil
      _f, api, diagnostics = setup([observer(seen,
                                             before_evaluation: lambda { |options|
                                               raise "before failed" if fail_in == "before"

                                               options
                                             },
                                             after_evaluation: lambda { |evaluation, _options|
                                               raise "after failed" if fail_in == "after"

                                               evaluation
                                             })])

      answers = %w[callback before after].map do |phase|
        fail_in = phase
        api[:evaluate].call({ type: "test", key: "first" }) do |_scope|
          raise "callback failed" if phase == "callback"

          { reason: "answered" }
        end
      end

      expect(answers.map { |evaluation| [evaluation[:reason], evaluation[:error].message] }).to eq([
                                                                                                    ["error", "callback failed"],
                                                                                                    ["error", "before failed"],
                                                                                                    ["error", "after failed"]
                                                                                                  ])
      expect(diagnostics.count("evaluation_error")).to eq(3)
      expect(seen.map { |one| one[2] }).to eq(%w[error error error])
    end

    it "evaluate answers error when the callback answers no reason, as one written for read would" do
      seen = []
      _f, api, diagnostics = setup([observer(seen)])

      evaluation = api[:evaluate].call({ type: "test", key: "first" }) { |scope| scope.match_conditions("*") }

      expect(evaluation).to include(type: "test", key: "first", reason: "error")
      expect(evaluation[:error]).to be_a(TypeError)
      expect(evaluation[:error].message).to match(/read/)
      expect(diagnostics.count("evaluation_error")).to eq(1)
      expect(seen).to eq([%w[test first error application]])
    end

    it "evaluate treats an answered error as a raised one, so it has an error and after_evaluation never gets it" do
      seen = []
      after = []
      _f, api, diagnostics = setup([observer(seen, after_evaluation: lambda { |evaluation, _options|
        after << evaluation[:reason]
        evaluation
      })])

      evaluation = api[:evaluate].call({ type: "test", key: "first" }) { |_scope| { reason: "error", details: {} } }

      expect(evaluation).to include(type: "test", key: "first", reason: "error")
      expect(evaluation[:error].message).to match(/Raise the error instead/)
      expect(diagnostics.count("evaluation_error")).to eq(1)
      expect(after).to eq([])
      expect(seen).to eq([%w[test first error application]])
    end

    it "an after_evaluation that returns no evaluation fails the evaluation, a getter's and a package's alike" do
      seen = []
      f, api, diagnostics = setup([{ name: "forgetful", after_evaluation: ->(_evaluation, _options) { nil } }, observer(seen)])

      expect(f.evaluate_flag("paid")).to include(key: "paid", reason: "error")
      expect(f.get_variable("theme")).to be_nil
      evaluation = api[:evaluate].call({ type: "test", key: "first" }) { |_scope| { reason: "answered", details: {} } }

      expect(evaluation).to include(type: "test", key: "first", reason: "error")
      expect(evaluation[:error].message).to match(/forgetful returned no evaluation/)
      expect(diagnostics.count("evaluation_error")).to eq(3)
      expect(seen.map { |one| one.first(3).join(" ") }).to eq(["flag paid error", "variable theme error", "test first error"])
    end

    it "a before_evaluation that returns no options fails the evaluation, a getter's, a global variable's and a package's alike" do
      seen = []
      after = []
      f, api, diagnostics = setup([{ name: "forgetful", before_evaluation: ->(_options) { nil } },
                                   { name: "next", before_evaluation: lambda { |options|
                                     after << options
                                     options
                                   } },
                                   observer(seen)])

      expect(f.evaluate_flag("paid")).to include(key: "paid", reason: "error", error: TypeError)
      expect(f.evaluate_variable("theme")).to include(key: "theme", reason: "error", error: TypeError)
      evaluation = api[:evaluate].call({ type: "test", key: "first" }) { |_scope| { reason: "answered" } }

      expect(evaluation).to include(type: "test", key: "first", reason: "error")
      expect(evaluation[:error].message).to eq("before_evaluation of forgetful returned no options")
      # The modules after it never get nothing as their options.
      expect(after).to eq([])
      expect(diagnostics.count("evaluation_error")).to eq(3)
      expect(seen.map { |one| one.first(3).join(" ") }).to eq(["flag paid error", "variable theme error", "test first error"])
    end

    it "read returns the callback's result as released: no after_evaluation, and nothing observed" do
      calls = []
      _f, api = setup([observer([], after_evaluation: lambda { |evaluation, _options|
        calls << "after"
        evaluation
      }, observe_evaluation: ->(_evaluation, _options) { calls << "observe" })])

      result = api[:read].call({ type: "schema", key: "signUp", context: { region: "eu" } }) do |scope|
        { matched: scope.match_conditions("*"), region: scope.context[:region] }
      end

      expect(result).to eq(matched: true, region: "eu")
      expect(calls).to eq([])
    end

    it "read fails only the condition that failed, with one evaluation_error that reaches the calling module too" do
      own = []
      api = nil
      f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "fatal", context: { userId: "user-1" })
      f.add_module(name: "package", setup: lambda { |module_api|
        api = module_api
        module_api[:on_diagnostic].call(->(diagnostic) { own << diagnostic[:code] }, level: "error")
      })

      result = api[:read].call({ type: "test", key: "first" }) do |scope|
        [scope.match_conditions([{ feature: "loop" }]), scope.match_conditions("*")]
      end
      evaluation = api[:evaluate].call({ type: "test", key: "first" }) { |scope| { reason: "answered", details: scope.match_conditions([{ feature: "loop" }]) } }

      expect(result).to eq([false, true])
      expect(evaluation[:reason]).to eq("error")
      expect(own).to eq(%w[evaluation_error evaluation_error])
    end
  end

  describe "errors" do
    it "lets no diagnostic handler or listener that raises a ScriptError stop later observers or escape a getter" do
      observed = []
      f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "error", context: { userId: "user-1" },
                                           on_diagnostic: ->(_diagnostic) { raise NotImplementedError, "handler" })
      f.on("error", ->(_details) { raise NotImplementedError, "listener" })
      f.add_module(name: "audit", observe_evaluation: ->(_evaluation, _options) { raise "observer failed" },
                   setup: ->(api) { api[:on_diagnostic].call(->(_diagnostic) { raise NotImplementedError, "subscription" }, level: "error") })
      f.add_module(name: "later", observe_evaluation: ->(evaluation, _options) { observed << evaluation[:key] })

      2.times { expect(f.is_enabled("paid")).to be(true) }

      expect(observed).to eq(%w[paid paid])
    end

    it "lets an interrupt in a dependency's module or observer pass through, and keeps working" do
      mode = nil
      f, api = setup([
                       { name: "stops", before_evaluation: lambda { |options|
                         raise Interrupt if mode == :before && options[:dependency_of]

                         options
                       } },
                       { name: "watch", observe_evaluation: ->(_evaluation, options) { raise Interrupt if mode == :observer && options[:source] == "dependency" } }
                     ])
      read = -> { api[:evaluate].call({ type: "test", key: "first" }) { |scope| { reason: "answered", details: scope.match_conditions([{ feature: "paid" }]) } } }

      mode = :before
      expect { f.is_enabled("checkout") }.to raise_error(Interrupt)
      expect { read.call }.to raise_error(Interrupt)
      mode = :observer
      expect { f.is_enabled("checkout") }.to raise_error(Interrupt)
      mode = nil
      expect(f.is_enabled("checkout")).to be(true)
      expect(read.call[:details]).to be(true)
    end

    it "reports a variation and a variable whose flag failed while bucketing once each, keeping their defaults" do
      seen = []
      f, _api, diagnostics = setup([{ name: "bucket", bucket_key: ->(_options) { raise "bucket key failed" } }, observer(seen)])

      expect(f.get_variable("plain", "limit", {}, default_variable_value: 9)).to eq(9)
      expect(f.get_variation("plain", {}, default_variation_value: "fallback")).to eq("fallback")

      expect(diagnostics).to eq(%w[evaluation_error evaluation_error])
      expect(seen).to eq([%w[variable plain error application], %w[variation plain error application]])
    end

    it "fails an evaluation for a ScriptError or a stack overflow a module raises, in every phase" do
      [NotImplementedError, SystemStackError, UncaughtThrowError].each do |kind|
        raises = kind == UncaughtThrowError ? -> { throw :nobody_catches } : -> { raise kind, "module failed" }
        seen = []
        f, api, diagnostics = setup([{ name: "broken", before_evaluation: ->(_options) { raises.call } }, observer(seen)])

        expect(f.evaluate_flag("paid")).to include(reason: "error", error: kind)
        expect(f.evaluate_variable("theme")).to include(reason: "error", error: kind)
        expect(api[:evaluate].call({ type: "test", key: "first" }) { |_scope| { reason: "answered" } }).to include(reason: "error", error: kind)
        expect(diagnostics.count("evaluation_error")).to eq(3), kind.name
        expect(seen.map { |one| one[2] }).to eq(%w[error error error]), kind.name
      end
    end

    it "lets an interrupt, an exit and a throw to the application's own catch pass through, and keeps working" do
      fail_with = nil
      f, api = setup([{ name: "stops", before_evaluation: lambda { |options|
        case fail_with
        when :interrupt then raise Interrupt
        when :exit then exit(1)
        when :throw then throw :done, :thrown
        end
        options
      } }])

      fail_with = :interrupt
      expect { f.is_enabled("paid") }.to raise_error(Interrupt)
      expect { api[:evaluate].call({ type: "test", key: "first" }) { |_scope| { reason: "answered" } } }.to raise_error(Interrupt)
      fail_with = :exit
      expect { f.get_variable("theme") }.to raise_error(SystemExit)
      fail_with = :throw
      expect(catch(:done) { f.is_enabled("checkout") }).to eq(:thrown)

      fail_with = nil
      expect(f.is_enabled("checkout")).to be(true)
      expect(f.get_variable("theme")).to eq("light")
    end
  end

  describe "module options" do
    it "keeps the instance's own state when a module builds its own options, a getter's, a global variable's and a package's" do
      after = []
      own = lambda do |options|
        { type: options[:type], key: options[:key], feature_key: options[:feature_key], variable_key: options[:variable_key],
          context: options[:context].merge(region: "eu") }.compact
      end
      f, api, diagnostics = setup([{ name: "own", before_evaluation: own, after_evaluation: lambda { |evaluation, _options|
        after << "#{evaluation[:type]} #{evaluation[:key]}"
        evaluation
      } }])

      expect(f.evaluate_flag("checkout")).to include(reason: "rule", enabled: true)
      expect(f.evaluate_variable("theme")).to include(reason: "variable_default", variable_value: "light")
      evaluation = api[:evaluate].call({ type: "test", key: "first" }) do |scope|
        { reason: "answered", details: [scope.match_conditions([{ feature: "paid" }]), scope.context[:region]] }
      end

      expect(evaluation).to eq(type: "test", key: "first", reason: "answered", details: [true, "eu"])
      expect(after).to eq(["flag paid", "flag checkout", "variable theme", "flag paid", "test first"])
      expect(diagnostics).to eq([])
    end

    it "lists every option of the SDK's own that modules never see" do
      used = Dir[File.expand_path("../lib/featurevisor/**/*.rb", __dir__)].flat_map do |path|
        File.read(path).scan(/\b(__featurevisor_[a-z_]+)\b/).flatten
      end.uniq.map(&:to_sym) - %i[__featurevisor_ __featurevisor_decoded_json]

      expect(used - Featurevisor::Evaluate.const_get(:PRIVATE_OPTIONS)).to eq([])
    end

    it "hands modules no option of the SDK's own, in any phase, a package's included" do
      seen = []
      f, api = setup([{
                       name: "spy",
                       before_evaluation: lambda { |options|
                         seen << options.keys
                         # A module that hands back an option of the SDK's own does not reach the next phase with it.
                         options.merge(__featurevisor_session: :forged)
                       },
                       after_evaluation: lambda { |evaluation, options|
                         seen << options.keys
                         evaluation
                       }
                     }])

      expect(f.is_enabled("checkout")).to be(true)
      expect(f.get_variable("theme")).to eq("light")
      api[:evaluate].call({ type: "test", key: "first" }) { |scope| { reason: "answered", details: scope.match_conditions([{ feature: "paid" }]) } }

      expect(seen.flatten.grep(/\A__featurevisor/)).to eq([])
      expect(seen.length).to be >= 10
    end
  end

  describe "threads and memory" do
    it "keeps no reference from a module to the instances it was added to" do
      shared = Featurevisor::Modules::FeaturevisorModule.new(name: "shared", observe_evaluation: ->(_evaluation, _options) {})
      ref = nil
      Thread.new do
        f = Featurevisor.create_featurevisor(datafile: datafile, log_level: "fatal", context: { userId: "user-1" }, modules: [shared])
        f.is_enabled("paid")
        ref = WeakRef.new(f)
        nil
      end.join
      5.times { GC.start(full_mark: true, immediate_sweep: true) }

      expect(ref.weakref_alive?).to be_falsey
      expect(shared.observe_evaluation?).to be(true)
    end

    it "loses no update when threads merge into the context and the sticky maps at once" do
      f, = setup
      child = f.spawn
      threads = 8.times.map do |index|
        Thread.new do
          50.times do |round|
            key = :"thread_#{index}_#{round}"
            f.set_context({ key => round })
            f.set_sticky_features({ key => { enabled: true } })
            child.set_context({ key => round })
            child.set_sticky_variables({ key => round })
          end
        end
      end
      threads.each(&:join)

      expect(f.get_context.keys.count { |key| key.to_s.start_with?("thread_") }).to eq(400)
      expect(child.get_context.keys.count { |key| key.to_s.start_with?("thread_") }).to eq(400)
      expect(f.instance_variable_get(:@sticky_features).length).to eq(400)
      expect(child.instance_variable_get(:@sticky_variables).length).to eq(400)
    end

    it "publishes the membership whole, so a module being added is seen with all its hooks or not at all" do
      gate = Queue.new
      go = Queue.new
      slow = Class.new(Featurevisor::Modules::FeaturevisorModule) do
        attr_accessor :gate, :go

        # Holds the change while the new membership is being worked out.
        def bucket_value?
          if (waiting = @gate)
            @gate = nil
            waiting << :inside
            @go.pop
          end
          super
        end
      end
      seen = []
      mod = slow.new(name: "late", after_evaluation: lambda { |evaluation, _options|
        seen << :after
        evaluation.merge(enabled: false)
      }, observe_evaluation: ->(evaluation, _options) { seen << [:observe, evaluation.key?(:key)] })
      mod.gate = gate
      mod.go = go
      f, = setup
      adding = Thread.new { f.add_module(mod) }
      gate.pop

      manager = f.instance_variable_get(:@modules_manager)
      expect([manager.modules.include?(mod), manager.after_evaluation?, manager.observers]).to eq([false, false, []])
      expect(f.evaluate_flag("paid")[:enabled]).to be(true)
      expect(seen).to eq([])

      go << :ok
      adding.join
      expect(f.evaluate_flag("paid")[:enabled]).to be(false)
      expect(seen).to eq([:after, [:observe, true]])
    end

    it "lets hooks and observers add and remove modules, and set the datafile, the context and sticky values, without a deadlock" do
      f = nil
      f, api = setup([{
                       name: "busy",
                       before_evaluation: lambda { |options|
                         f.set_context({ touched: true })
                         options
                       },
                       after_evaluation: lambda { |evaluation, _options|
                         f.add_module(name: "temporary", observe_evaluation: ->(_evaluation, _options) {})&.call
                         evaluation
                       },
                       observe_evaluation: lambda { |evaluation, _options|
                         f.set_datafile(datafile("2"), true) if evaluation[:key] == "checkout"
                         f.set_sticky_features({ other: { enabled: true } })
                       }
                     }])
      result = nil
      reading = Thread.new do
        result = [f.is_enabled("checkout"), f.get_variable("theme"),
                  api[:evaluate].call({ type: "test", key: "first" }) { |scope| { reason: "answered", details: scope.match_conditions([{ feature: "paid" }]) } }[:reason]]
      end

      expect(reading.join(5)).not_to be_nil
      expect(result).to eq([true, "light", "answered"])
    end

    it "keeps every thread's observations its own, with everything changing at once on other threads" do
      require "featurevisor/schemas"
      schemas_datafile = lambda do |revision|
        datafile(revision).merge(schemas: { form: { hash: "h1", type: "object", properties: { name: { type: "string", minLength: 2 } },
                                                    mutations: [{ key: "paidOnly", conditions: [{ feature: "paid" }],
                                                                  operations: [{ op: "set", path: %w[properties name minLength], value: 3 }] }] } })
      end
      errors = Queue.new
      f = Featurevisor.create_featurevisor(datafile: schemas_datafile.call("1"), log_level: "error", context: { userId: "user-1" },
                                           on_diagnostic: ->(diagnostic) { errors << diagnostic[:code] })
      # Every evaluation yields to the other threads before and after it, so they change
      # things in the middle of a read, dependencies included.
      f.add_module(name: "yields", before_evaluation: lambda { |options|
        Thread.pass
        options
      })
      # Each reader records what it observes itself, and reads once more from inside an observer.
      f.add_module(name: "recorder", observe_evaluation: lambda { |evaluation, options|
        Thread.pass
        list = Thread.current[:seen]
        list << [evaluation[:type], evaluation[:key], options[:source], evaluation[:reason] == "error"] if list
      })
      f.add_module(name: "reentrant", observe_evaluation: lambda { |evaluation, options|
        next if Thread.current[:inside] || Thread.current[:seen].nil?
        next unless (evaluation[:key] == "plain" && evaluation[:type] == "variation") || (evaluation[:key] == "paid" && options[:source] == "bulk")

        Thread.current[:inside] = true
        begin
          f.is_enabled("paid")
        ensure
          Thread.current[:inside] = false
        end
      })
      api = nil
      f.add_module(name: "@featurevisor/test", setup: ->(module_api) { api = module_api })
      s = Featurevisor::Schemas.create(f)
      expected = [
        %w[flag paid dependency], %w[flag checkout application],
        %w[variation plain application], %w[flag paid application],
        %w[variable plain application], %w[variable theme application],
        %w[flag paid dependency], %w[flag checkout application],
        %w[flag paid bulk], %w[flag paid application], %w[flag paid dependency], %w[flag checkout bulk],
        %w[variable theme bulk],
        %w[flag paid dependency], %w[test first application],
        %w[flag paid dependency], %w[schema form application]
      ].map { |row| row + [false] }

      failures = Queue.new
      writing = true
      readers = 4.times.map do |index|
        Thread.new do
          Thread.current[:seen] = []
          rounds = 0
          while writing
            Thread.current[:seen].clear
            child = f.spawn(userId: "user-#{index}")
            values = [
              f.is_enabled("checkout"), f.get_variation("plain"), f.get_variable("plain", "limit"), f.get_variable("theme"),
              child.is_enabled("checkout"), f.get_feature_evaluations({}, %w[paid checkout])["checkout"][:enabled],
              child.get_variable_evaluations({}, ["theme"])["theme"],
              api[:evaluate].call({ type: "test", key: "first" }) { |scope| { reason: "answered", details: scope.match_conditions([{ feature: "paid" }]) } }[:details],
              s.validate("form", { "name" => "ab" }).valid?
            ]
            failures << [index, :values, values] unless values == [true, "treatment", 5, "light", true, true, "light", true, false]
            failures << [index, :seen, Thread.current[:seen].dup] unless Thread.current[:seen] == expected
            rounds += 1
            # Readers yield each round, so the writers change things between and during their reads.
            Thread.pass
          end
          rounds
        rescue Exception => e # rubocop:disable Lint/RescueException
          failures << [index, e.class, e.message]
          0
        end
      end
      # A fixed number of changes each, made while the readers read.
      changes = 600
      writers = [
        Thread.new do
          changes.times do |round|
            remove = f.add_module(name: "flaky-#{round}", before_evaluation: ->(options) { options },
                                  observe_evaluation: ->(_evaluation, _options) { raise "observer failed" },
                                  after_evaluation: ->(evaluation, _options) { evaluation })
            Thread.pass
            round.even? ? remove&.call : f.remove_module("flaky-#{round}")
          end
          changes
        end,
        Thread.new do
          changes.times do |round|
            f.set_datafile(schemas_datafile.call((round + 2).to_s), round.even?)
            Thread.pass
          end
          changes
        end,
        Thread.new do
          changes.times do |round|
            f.set_context({ round: round })
            f.set_sticky_features({ "other-#{round % 5}": { enabled: true } })
            Thread.pass
          end
          changes
        end
      ]
      made = writers.map(&:value)
      writing = false
      rounds = readers.map(&:value)

      collected = []
      collected << failures.pop until failures.empty?
      codes = []
      codes << errors.pop until errors.empty?
      expect(made).to eq([changes] * 3)
      expect(collected).to eq([])
      expect(rounds).to all(be > 0)
      expect(codes - %w[module_observer_error]).to eq([])
      expect(codes).to include("module_observer_error")
    end
  end
end
