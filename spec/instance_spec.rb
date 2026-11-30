require "featurevisor"

RSpec.describe "sdk: instance" do
  it "should be a function" do
    expect(Featurevisor.respond_to?(:create_featurevisor)).to be true
    expect(Featurevisor.respond_to?(:create_instance)).to be false
    expect(Featurevisor.respond_to?(:create_logger)).to be false
  end

  it "should create instance with datafile content" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {},
        segments: {}
      }
    )

    expect(sdk.respond_to?(:get_variation)).to be true
    expect(sdk.get_schema_version).to eq("2")
    expect(sdk.get_feature_keys).to eq([])
  end

  it "subscribes to events with a block or a callable" do
    sdk = Featurevisor.create_featurevisor(log_level: "fatal")
    seen = []

    from_block = sdk.on("context_set") { |event| seen << [:block, event[:context]] }
    sdk.on("context_set", ->(event) { seen << [:callable, event[:context]] })
    sdk.set_context({ country: "nl" })
    from_block.call
    sdk.set_context({ country: "de" })

    expect(seen).to eq([
      [:block, { country: "nl" }],
      [:callable, { country: "nl" }],
      [:callable, { country: "de" }]
    ])
  end

  it "reports lifecycle mutation diagnostics" do
    diagnostics = []
    sdk = Featurevisor.create_featurevisor(
      log_level: "debug",
      on_diagnostic: ->(diagnostic) { diagnostics << diagnostic }
    )

    sdk.set_datafile(schemaVersion: "2", revision: "1", segments: {}, features: {})
    sdk.set_sticky_features(test: { enabled: true })
    sdk.set_context(country: "nl")

    codes = diagnostics.map { |diagnostic| diagnostic[:code] }
    expect(codes).to include("datafile_set", "sticky_features_set", "context_set")
  end

  it "should configure plain bucketBy" do
    captured_bucket_key = ""

    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 100_000] },
                  { variation: "treatment", range: [0, 0] }
                ]
              }
            ]
          }
        },
        segments: {}
      },
      modules: [
        {
          name: "unit-test",
          bucket_key: ->(options) {
            captured_bucket_key = options[:bucket_key]
            options[:bucket_key]
          }
        }
      ]
    )

    feature_key = "test"
    context = {
      userId: "123"
    }

    expect(sdk.is_enabled(feature_key, context)).to be true
    expect(sdk.get_variation(feature_key, context)).to eq("control")
    expect(captured_bucket_key).to eq("123.test")
  end

  it "should configure and bucketBy" do
    captured_bucket_key = ""

    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: ["userId", "organizationId"],
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 100_000] },
                  { variation: "treatment", range: [0, 0] }
                ]
              }
            ]
          }
        },
        segments: {}
      },
      modules: [
        {
          name: "unit-test",
          bucket_key: ->(options) {
            captured_bucket_key = options[:bucket_key]
            options[:bucket_key]
          }
        }
      ]
    )

    feature_key = "test"
    context = {
      userId: "123",
      organizationId: "456"
    }

    expect(sdk.get_variation(feature_key, context)).to eq("control")
    expect(captured_bucket_key).to eq("123.456.test")
  end

  it "should configure or bucketBy" do
    captured_bucket_key = ""

    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: { or: ["userId", "deviceId"] },
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 100_000] },
                  { variation: "treatment", range: [0, 0] }
                ]
              }
            ]
          }
        },
        segments: {}
      },
      modules: [
        {
          name: "unit-test",
          bucket_key: ->(options) {
            captured_bucket_key = options[:bucket_key]
            options[:bucket_key]
          }
        }
      ]
    )

    expect(
      sdk.is_enabled("test", {
        userId: "123",
        deviceId: "456"
      })
    ).to be true

    expect(
      sdk.get_variation("test", {
        userId: "123",
        deviceId: "456"
      })
    ).to eq("control")
    expect(captured_bucket_key).to eq("123.test")

    expect(
      sdk.get_variation("test", {
        deviceId: "456"
      })
    ).to eq("control")
    expect(captured_bucket_key).to eq("456.test")
  end

  it "should intercept context: before module" do
    intercepted = false
    intercepted_feature_key = ""
    intercepted_variable_key = ""

    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 100_000] },
                  { variation: "treatment", range: [0, 0] }
                ]
              }
            ]
          }
        },
        segments: {}
      },
      modules: [
        {
          name: "unit-test",
          before_evaluation: ->(options) {
            feature_key = options[:feature_key]
            variable_key = options[:variable_key]

            intercepted = true
            intercepted_feature_key = feature_key
            intercepted_variable_key = variable_key

            options
          }
        }
      ]
    )

    variation = sdk.get_variation("test", {
      userId: "123"
    })

    expect(variation).to eq("control")
    expect(intercepted).to be true
    expect(intercepted_feature_key).to eq("test")
    expect(intercepted_variable_key).to be_nil
  end

  it "should intercept value: after module" do
    intercepted = false
    intercepted_feature_key = ""
    intercepted_variable_key = ""

    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 100_000] },
                  { variation: "treatment", range: [0, 0] }
                ]
              }
            ]
          }
        },
        segments: {}
      },
      modules: [
        {
          name: "unit-test",
          after_evaluation: ->(evaluation, options) {
            feature_key = options[:feature_key]
            variable_key = options[:variable_key]

            intercepted = true
            intercepted_feature_key = feature_key
            intercepted_variable_key = variable_key

            evaluation[:variation_value] = "control_intercepted" # manipulating value here
            evaluation
          }
        }
      ]
    )

    variation = sdk.get_variation("test", {
      userId: "123"
    })

    expect(variation).to eq("control_intercepted") # should not be "control" any more
    expect(intercepted).to be true
    expect(intercepted_feature_key).to eq("test")
    expect(intercepted_variable_key).to be_nil
  end

  it "should initialize with sticky features" do
    datafile_content = {
      schemaVersion: "2",
      revision: "1.0",
      features: {
        test: {
          key: "test",
          bucketBy: "userId",
          variations: [{ value: "control" }, { value: "treatment" }],
          traffic: [
            {
              key: "1",
              segments: "*",
              percentage: 100_000,
              allocation: [
                { variation: "control", range: [0, 0] },
                { variation: "treatment", range: [0, 100_000] }
              ]
            }
          ]
        }
      },
      segments: {}
    }

    sdk = Featurevisor.create_featurevisor(
      sticky_features: {
        test: {
          enabled: true,
          variation: "control",
          variables: {
            color: "red"
          }
        }
      }
    )

    # initially control
    expect(
      sdk.get_variation("test", {
        userId: "123"
      })
    ).to eq("control")

    expect(
      sdk.get_variable("test", "color", {
        userId: "123"
      })
    ).to eq("red")

    sdk.set_datafile(datafile_content)

    # still control after setting datafile
    expect(
      sdk.get_variation("test", {
        userId: "123"
      })
    ).to eq("control")

    # unsetting sticky features will make it treatment
    sdk.set_sticky_features({}, true)
    expect(
      sdk.get_variation("test", {
        userId: "123"
      })
    ).to eq("treatment")
  end

  it "should honour simple required features" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          requiredKey: {
            key: "requiredKey",
            bucketBy: "userId",
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 0, # disabled
                allocation: []
              }
            ]
          },
          myKey: {
            key: "myKey",
            bucketBy: "userId",
            requiredFeatures: ["requiredKey"],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        },
        segments: {}
      }
    )

    # should be disabled because required is disabled
    expect(sdk.is_enabled("myKey")).to be false

    # enabling required should enable the feature too
    sdk2 = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          requiredKey: {
            key: "requiredKey",
            bucketBy: "userId",
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000, # enabled
                allocation: []
              }
            ]
          },
          myKey: {
            key: "myKey",
            bucketBy: "userId",
            requiredFeatures: ["requiredKey"],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        },
        segments: {}
      }
    )
    expect(sdk2.is_enabled("myKey")).to be true
  end

  it "should honour required features with variation" do
    # should be disabled because required has different variation
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          requiredKey: {
            key: "requiredKey",
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 0] },
                  { variation: "treatment", range: [0, 100_000] }
                ]
              }
            ]
          },
          myKey: {
            key: "myKey",
            bucketBy: "userId",
            requiredFeatures: [
              {
                feature: "requiredKey",
                variation: "control" # different variation
              }
            ],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        },
        segments: {}
      }
    )

    expect(sdk.is_enabled("myKey")).to be false

    # child should be enabled because required has desired variation
    sdk2 = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          requiredKey: {
            key: "requiredKey",
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 0] },
                  { variation: "treatment", range: [0, 100_000] }
                ]
              }
            ]
          },
          myKey: {
            key: "myKey",
            bucketBy: "userId",
            requiredFeatures: [
              {
                feature: "requiredKey",
                variation: "treatment" # desired variation
              }
            ],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        },
        segments: {}
      }
    )
    expect(sdk2.is_enabled("myKey")).to be true
  end

  it "should emit warnings for deprecated feature" do
    deprecated_count = 0

    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 100_000] },
                  { variation: "treatment", range: [0, 0] }
                ]
              }
            ]
          },
          deprecatedTest: {
            key: "deprecatedTest",
            deprecated: true,
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 100_000] },
                  { variation: "treatment", range: [0, 0] }
                ]
              }
            ]
          }
        },
        segments: {}
      },
      on_diagnostic: ->(diagnostic) {
          if diagnostic[:code] == "deprecated_feature"
            deprecated_count += 1
          end
        }
    )

    test_variation = sdk.get_variation("test", {
      userId: "123"
    })
    deprecated_test_variation = sdk.get_variation("deprecatedTest", {
      userId: "123"
    })

    expect(test_variation).to eq("control")
    expect(deprecated_test_variation).to eq("control")
    expect(deprecated_count).to eq(1)
  end

  it "should check if enabled for overridden flags from rules" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            traffic: [
              {
                key: "2",
                segments: ["netherlands"],
                percentage: 100_000,
                enabled: false,
                allocation: []
              },
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        },
        segments: {
          netherlands: {
            key: "netherlands",
            conditions: JSON.generate([
              {
                attribute: "country",
                operator: "equals",
                value: "nl"
              }
            ])
          }
        }
      }
    )

    expect(sdk.is_enabled("test", { userId: "user-123", country: "de" })).to be true
    expect(sdk.is_enabled("test", { userId: "user-123", country: "nl" })).to be false
  end

  it "ignores legacy feature ranges and retains traffic percentage boundaries" do
    bucket_value = 10_000

    sdk = Featurevisor.create_featurevisor(
      modules: [
        {
          name: "unit-test",
          bucket_value: ->(options) {
            bucket_value
          }
        }
      ],
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          mutex: {
            key: "mutex",
            bucketBy: "userId",
            ranges: [[50_000, 100_000]],
            traffic: [{ key: "1", segments: "*", percentage: 50_000, allocation: [] }]
          }
        },
        segments: {}
      }
    )

    expect(sdk.is_enabled("test")).to be false
    expect(sdk.is_enabled("test", { userId: "123" })).to be false

    bucket_value = 40_000
    expect(sdk.is_enabled("mutex", { userId: "123" })).to be true

    bucket_value = 50_000
    expect(sdk.is_enabled("mutex", { userId: "123" })).to be true

    bucket_value = 60_000
    expect(sdk.is_enabled("mutex", { userId: "123" })).to be false
  end

  it "should get variation" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            variations: [{ value: "control" }, { value: "treatment" }],
            force: [
              {
                conditions: [{ attribute: "userId", operator: "equals", value: "user-gb" }],
                enabled: false
              },
              {
                segments: ["netherlands"],
                enabled: false
              }
            ],
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 0] },
                  { variation: "treatment", range: [0, 100_000] }
                ]
              }
            ]
          },
          testWithNoVariation: {
            key: "testWithNoVariation",
            bucketBy: "userId",
            traffic: [
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        },
        segments: {
          netherlands: {
            key: "netherlands",
            conditions: JSON.generate([
              {
                attribute: "country",
                operator: "equals",
                value: "nl"
              }
            ])
          }
        }
      }
    )

    context = {
      userId: "123"
    }

    expect(sdk.get_variation("test", context)).to eq("treatment")
    expect(sdk.get_variation("test", { userId: "user-ch" })).to eq("treatment")

    # non existing
    expect(sdk.get_variation("nonExistingFeature", context)).to be_nil

    # disabled
    expect(sdk.get_variation("test", { userId: "user-gb" })).to be_nil
    expect(sdk.get_variation("test", { userId: "user-gb" })).to be_nil
    expect(sdk.get_variation("test", { userId: "123", country: "nl" })).to be_nil

    # no variation
    expect(sdk.get_variation("testWithNoVariation", context)).to be_nil
  end

  it "should get variable" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            variablesSchema: {
              color: {
                key: "color",
                type: "string",
                defaultValue: "red"
              },
              showSidebar: {
                key: "showSidebar",
                type: "boolean",
                defaultValue: false
              },
              sidebarTitle: {
                key: "sidebarTitle",
                type: "string",
                defaultValue: "sidebar title"
              },
              count: {
                key: "count",
                type: "integer",
                defaultValue: 0
              },
              price: {
                key: "price",
                type: "double",
                defaultValue: 9.99
              },
              paymentMethods: {
                key: "paymentMethods",
                type: "array",
                defaultValue: ["paypal", "creditcard"]
              },
              flatConfig: {
                key: "flatConfig",
                type: "object",
                defaultValue: {
                  key: "value"
                }
              },
              nestedConfig: {
                key: "nestedConfig",
                type: "json",
                defaultValue: JSON.generate({
                  key: {
                    nested: "value"
                  }
                })
              }
            },
            variations: [
              { value: "control" },
              {
                value: "treatment",
                variables: {
                  showSidebar: true,
                  sidebarTitle: "sidebar title from variation"
                },
                variableOverrides: {
                  showSidebar: [
                    {
                      segments: ["netherlands"],
                      value: false
                    },
                    {
                      conditions: [
                        {
                          attribute: "country",
                          operator: "equals",
                          value: "de"
                        }
                      ],
                      value: false
                    }
                  ],
                  sidebarTitle: [
                    {
                      segments: ["netherlands"],
                      value: "Dutch title"
                    },
                    {
                      conditions: [
                        {
                          attribute: "country",
                          operator: "equals",
                          value: "de"
                        }
                      ],
                      value: "German title"
                    }
                  ]
                }
              }
            ],
            force: [
              {
                conditions: [{ attribute: "userId", operator: "equals", value: "user-ch" }],
                enabled: true,
                variation: "control",
                variables: {
                  color: "red and white"
                }
              },
              {
                conditions: [{ attribute: "userId", operator: "equals", value: "user-gb" }],
                enabled: false
              },
              {
                conditions: [
                  { attribute: "userId", operator: "equals", value: "user-forced-variation" }
                ],
                enabled: true,
                variation: "treatment"
              }
            ],
            traffic: [
              # belgium
              {
                key: "2",
                segments: ["belgium"],
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 0] },
                  {
                    variation: "treatment",
                    range: [0, 100_000]
                  }
                ],
                variation: "control",
                variables: {
                  color: "black"
                }
              },
              # everyone
              {
                key: "1",
                segments: "*",
                percentage: 100_000,
                allocation: [
                  { variation: "control", range: [0, 0] },
                  {
                    variation: "treatment",
                    range: [0, 100_000]
                  }
                ]
              }
            ]
          },
          anotherTest: {
            key: "test",
            bucketBy: "userId",
            traffic: [
              # everyone
              {
                key: "1",
                segments: "*",
                percentage: 100_000
              }
            ]
          }
        },
        segments: {
          netherlands: {
            key: "netherlands",
            conditions: JSON.generate([
              {
                attribute: "country",
                operator: "equals",
                value: "nl"
              }
            ])
          },
          belgium: {
            key: "belgium",
            conditions: JSON.generate([
              {
                attribute: "country",
                operator: "equals",
                value: "be"
              }
            ])
          }
        }
      }
    )

    context = {
      userId: "123"
    }

    evaluated_features = sdk.get_feature_evaluations(context)
    expect(evaluated_features).to eq({
      test: {
        enabled: true,
        variation: "treatment",
        variables: {
          color: "red",
          showSidebar: true,
          sidebarTitle: "sidebar title from variation",
          count: 0,
          price: 9.99,
          paymentMethods: ["paypal", "creditcard"],
          flatConfig: {
            key: "value"
          },
          nestedConfig: {
            key: {
              nested: "value"
            }
          }
        }
      },
      anotherTest: {
        enabled: true
      }
    })

    expect(sdk.get_variation("test", context)).to eq("treatment")
    expect(
      sdk.get_variation("test", {
        **context,
        country: "be"
      })
    ).to eq("control")
    expect(sdk.get_variation("test", { userId: "user-ch" })).to eq("control")

    expect(sdk.get_variable("test", "color", context)).to eq("red")
    expect(sdk.get_variable_string("test", "color", context)).to eq("red")
    expect(sdk.get_variable("test", "color", { **context, country: "be" })).to eq("black")
    expect(sdk.get_variable("test", "color", { userId: "user-ch" })).to eq("red and white")

    expect(sdk.get_variable("test", "showSidebar", context)).to be true
    expect(sdk.get_variable_boolean("test", "showSidebar", context)).to be true
    expect(
      sdk.get_variable_boolean("test", "showSidebar", {
        **context,
        country: "nl"
      })
    ).to be false
    expect(
      sdk.get_variable_boolean("test", "showSidebar", {
        **context,
        country: "de"
      })
    ).to be false

    expect(
      sdk.get_variable_string("test", "sidebarTitle", {
        userId: "user-forced-variation",
        country: "de"
      })
    ).to eq("German title")
    expect(
      sdk.get_variable_string("test", "sidebarTitle", {
        userId: "user-forced-variation",
        country: "nl"
      })
    ).to eq("Dutch title")
    expect(
      sdk.get_variable_string("test", "sidebarTitle", {
        userId: "user-forced-variation",
        country: "be"
      })
    ).to eq("sidebar title from variation")

    expect(sdk.get_variable("test", "count", context)).to eq(0)
    expect(sdk.get_variable_integer("test", "count", context)).to eq(0)

    expect(sdk.get_variable("test", "price", context)).to eq(9.99)
    expect(sdk.get_variable_number("test", "price", context)).to eq(9.99)

    expect(sdk.get_variable("test", "paymentMethods", context)).to eq(["paypal", "creditcard"])
    expect(sdk.get_variable_array("test", "paymentMethods", context)).to eq([
      "paypal",
      "creditcard"
    ])

    expect(sdk.get_variable("test", "flatConfig", context)).to eq({
      key: "value"
    })
    expect(sdk.get_variable_object("test", "flatConfig", context)).to eq({
      key: "value"
    })

    expect(sdk.get_variable("test", "nestedConfig", context)).to eq({
      key: {
        nested: "value"
      }
    })
    expect(sdk.get_variable_json("test", "nestedConfig", context)).to eq({
      key: {
        nested: "value"
      }
    })

    # non existing
    expect(sdk.get_variable("test", "nonExisting", context)).to be_nil
    expect(sdk.get_variable("nonExistingFeature", "nonExisting", context)).to be_nil

    # disabled
    expect(sdk.get_variable("test", "color", { userId: "user-gb" })).to be_nil
  end

  it "should get variables without any variations" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        segments: {
          netherlands: {
            key: "netherlands",
            conditions: JSON.generate([
              {
                attribute: "country",
                operator: "equals",
                value: "nl"
              }
            ])
          }
        },
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            variablesSchema: {
              color: {
                key: "color",
                type: "string",
                defaultValue: "red"
              }
            },
            traffic: [
              {
                key: "1",
                segments: "netherlands",
                percentage: 100_000,
                variables: {
                  color: "orange"
                },
                allocation: []
              },
              {
                key: "2",
                segments: "*",
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        }
      }
    )

    default_context = {
      userId: "123"
    }

    # test default value
    expect(
      sdk.get_variable("test", "color", {
        **default_context
      })
    ).to eq("red")

    # test override
    expect(
      sdk.get_variable("test", "color", {
        **default_context,
        country: "nl"
      })
    ).to eq("orange")
  end

  it "should check if enabled for individually named segments" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        features: {
          test: {
            key: "test",
            bucketBy: "userId",
            traffic: [
              { key: "1", segments: "netherlands", percentage: 100_000, allocation: [] },
              {
                key: "2",
                segments: JSON.generate(["iphone", "unitedStates"]),
                percentage: 100_000,
                allocation: []
              }
            ]
          }
        },
        segments: {
          netherlands: {
            key: "netherlands",
            conditions: JSON.generate([
              {
                attribute: "country",
                operator: "equals",
                value: "nl"
              }
            ])
          },
          iphone: {
            key: "iphone",
            conditions: JSON.generate([
              {
                attribute: "device",
                operator: "equals",
                value: "iphone"
              }
            ])
          },
          unitedStates: {
            key: "unitedStates",
            conditions: JSON.generate([
              {
                attribute: "country",
                operator: "equals",
                value: "us"
              }
            ])
          }
        }
      }
    )

    expect(sdk.is_enabled("test")).to be false
    expect(sdk.is_enabled("test", { userId: "123" })).to be false
    expect(sdk.is_enabled("test", { userId: "123", country: "de" })).to be false
    expect(sdk.is_enabled("test", { userId: "123", country: "us" })).to be false

    expect(sdk.is_enabled("test", { userId: "123", country: "nl" })).to be true
    expect(sdk.is_enabled("test", { userId: "123", country: "us", device: "iphone" })).to be true
  end

  it "should handle JSON string datafile with automatic parsing" do
    json_datafile = '{
      "schemaVersion": "2",
      "revision": "1.0",
      "features": {
        "test": {
          "key": "test",
          "bucketBy": "userId",
          "variations": [
            { "value": "control" },
            { "value": "treatment" }
          ],
          "traffic": [
            {
              "key": "1",
              "segments": "*",
              "percentage": 100000,
              "allocation": [
                { "variation": "control", "range": [0, 100000] },
                { "variation": "treatment", "range": [0, 0] }
              ]
            }
          ]
        }
      },
      "segments": {}
    }'

    sdk = Featurevisor.create_featurevisor(datafile: json_datafile)

    expect(sdk.get_revision).to eq("1.0")
    expect(sdk.get_feature("test")).to be_a(Hash)
    expect(sdk.get_feature("test")[:key]).to eq("test")
    expect(sdk.get_feature("test")[:bucketBy]).to eq("userId")
    expect(sdk.is_enabled("test", { userId: "123" })).to be true
    expect(sdk.get_variation("test", { userId: "123" })).to eq("control")
  end

  it "should handle JSON string when setting datafile" do
    sdk = Featurevisor.create_featurevisor

    json_datafile = '{
      "schemaVersion": "2",
      "revision": "2.0",
      "features": {
        "newFeature": {
          "key": "newFeature",
          "bucketBy": "userId",
          "traffic": [
            {
              "key": "1",
              "segments": "*",
              "percentage": 100000,
              "allocation": []
            }
          ]
        }
      },
      "segments": {}
    }'

    sdk.set_datafile(json_datafile)

    expect(sdk.get_revision).to eq("2.0")
    expect(sdk.get_feature("newFeature")).to be_a(Hash)
    expect(sdk.get_feature("newFeature")[:key]).to eq("newFeature")
    expect(sdk.get_feature("newFeature")[:bucketBy]).to eq("userId")
    expect(sdk.is_enabled("newFeature", { userId: "123" })).to be true
  end

  it "should work with manually parsed JSON using symbolize_names: true" do
    json_string = '{
      "schemaVersion": "2",
      "revision": "3.0",
      "features": {
        "manualTest": {
          "key": "manualTest",
          "bucketBy": "userId",
          "traffic": [
            {
              "key": "1",
              "segments": "*",
              "percentage": 100000,
              "allocation": []
            }
          ]
        }
      },
      "segments": {}
    }'

    # Parse with symbolize_names: true as documented
    datafile = JSON.parse(json_string, symbolize_names: true)
    sdk = Featurevisor.create_featurevisor(datafile: datafile)

    expect(sdk.get_revision).to eq("3.0")
    expect(sdk.get_feature("manualTest")).to be_a(Hash)
    expect(sdk.get_feature("manualTest")[:key]).to eq("manualTest")
    expect(sdk.is_enabled("manualTest", { userId: "123" })).to be true
  end

  it "should merge datafiles by default and preserve featurevisorVersion" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        featurevisorVersion: "3.0.0",
        segments: {},
        features: {
          firstFeature: {
            key: "firstFeature",
            bucketBy: "userId",
            traffic: [{ key: "1", segments: "*", percentage: 100_000, allocation: [] }]
          }
        }
      }
    )

    sdk.set_datafile(
      {
        schemaVersion: "2",
        revision: "2.0",
        featurevisorVersion: "3.1.0",
        segments: {},
        features: {
          secondFeature: {
            key: "secondFeature",
            bucketBy: "userId",
            traffic: [{ key: "1", segments: "*", percentage: 100_000, allocation: [] }]
          }
        }
      }
    )

    expect(sdk.get_revision).to eq("2.0")
    reader = sdk.instance_variable_get(:@datafile)
    expect(reader.featurevisor_version).to eq("3.1.0")
    expect(sdk.get_feature("firstFeature")).to be_a(Hash)
    expect(sdk.get_feature("secondFeature")).to be_a(Hash)
  end

  it "should replace datafile when replace is true" do
    sdk = Featurevisor.create_featurevisor(
      datafile: {
        schemaVersion: "2",
        revision: "1.0",
        segments: {},
        features: {
          firstFeature: {
            key: "firstFeature",
            bucketBy: "userId",
            traffic: [{ key: "1", segments: "*", percentage: 100_000, allocation: [] }]
          }
        }
      }
    )

    sdk.set_datafile(
      {
        schemaVersion: "2",
        revision: "2.0",
        segments: {},
        features: {
          secondFeature: {
            key: "secondFeature",
            bucketBy: "userId",
            traffic: [{ key: "1", segments: "*", percentage: 100_000, allocation: [] }]
          }
        }
      },
      true
    )

    expect(sdk.get_feature("firstFeature")).to be_nil
    expect(sdk.get_feature("secondFeature")).to be_a(Hash)
  end

  it "should include replaced flag in datafile_set events" do
    events = []
    sdk = Featurevisor.create_featurevisor
    sdk.on("datafile_set", ->(event) { events << event })

    sdk.set_datafile({ schemaVersion: "2", revision: "1.0", segments: {}, features: {} })
    sdk.set_datafile({ schemaVersion: "2", revision: "2.0", segments: {}, features: {} }, true)

    expect(events.map { |event| event[:replaced] }).to eq([false, true])
  end

  it "accepts a datafile hash with string keys" do
    sdk = Featurevisor.create_featurevisor
    sdk.set_datafile({ "schemaVersion" => "2", "revision" => "string-keys", "segments" => {}, "features" => {} })

    expect(sdk.get_revision).to eq("string-keys")
  end

  it "should run module setup and close lifecycle callbacks" do
    setup_revision = nil
    closed = false

    sdk = Featurevisor.create_featurevisor(
      modules: [
        {
          name: "lifecycle",
          setup: ->(api) { setup_revision = api[:get_revision].call },
          close: -> { closed = true }
        }
      ]
    )

    expect(setup_revision).to eq("unknown")

    sdk.close

    expect(closed).to be true
  end

  it "should report duplicate module diagnostics and emit error events" do
    diagnostics = []
    errors = []
    sdk = Featurevisor.create_featurevisor(
      log_level: "error",
      on_diagnostic: ->(diagnostic) { diagnostics << diagnostic },
      modules: [{ name: "duplicate" }]
    )
    sdk.on("error", ->(event) { errors << event })

    result = sdk.add_module(name: "duplicate")

    expect(result).to be_nil
    expect(diagnostics.last).to include(
      level: "error",
      code: "duplicate_module",
      moduleName: "duplicate",
      details: {}
    )
    expect(errors.last).to include(diagnostic: include(code: "duplicate_module"))
  end

  it "should report module close errors and keep closing remaining modules" do
    diagnostics = []
    errors = []
    closed = []

    sdk = Featurevisor.create_featurevisor(
      log_level: "error",
      on_diagnostic: ->(diagnostic) { diagnostics << diagnostic },
      modules: [
        {
          name: "first",
          close: -> {
            closed << "first"
            raise "first close failed"
          }
        },
        {
          name: "second",
          close: -> { closed << "second" }
        }
      ]
    )
    sdk.on("error", ->(event) { errors << event })

    sdk.close

    expect(closed).to eq(%w[first second])
    expect(diagnostics).to include(
      include(
        level: "error",
        code: "module_close_error",
        moduleName: "first",
        originalError: be_a(RuntimeError),
        details: {}
      )
    )
    expect(errors).to include(include(diagnostic: include(code: "module_close_error", moduleName: "first")))
  end

  it "should report module close errors from unsubscribe once" do
    diagnostics = []

    sdk = Featurevisor.create_featurevisor(
      log_level: "error",
      on_diagnostic: ->(diagnostic) { diagnostics << diagnostic }
    )

    unsubscribe = sdk.add_module(
      name: "dynamic",
      close: -> { raise "dynamic close failed" }
    )
    unsubscribe.call
    unsubscribe.call

    expect(diagnostics.count { |diagnostic| diagnostic[:code] == "module_close_error" && diagnostic[:moduleName] == "dynamic" }).to eq(1)
  end

  it "should support module diagnostic subscribe and report behavior" do
    module_api = nil
    received_by_instance = []
    received_by_module = []

    sdk = Featurevisor.create_featurevisor(
      on_diagnostic: ->(diagnostic) { received_by_instance << diagnostic },
      modules: [
        {
          name: "listener",
          setup: ->(api) {
            api[:on_diagnostic].call(->(diagnostic) { received_by_module << diagnostic })
          }
        },
        {
          name: "reporter",
          setup: ->(api) { module_api = api }
        }
      ]
    )

    module_api[:report_diagnostic].call(level: "warn", code: "module_warning", message: "module warning")

    expect(received_by_instance.last).to include(code: "module_warning", module: "reporter")
    expect(received_by_module.last).to include(code: "module_warning", module: "reporter")

    sdk.remove_module("listener")
    module_api[:report_diagnostic].call(level: "warn", code: "after_remove", message: "after remove")

    expect(received_by_instance.last).to include(code: "after_remove", module: "reporter")
    expect(received_by_module.last).to include(code: "module_warning", module: "reporter")
  end

  it "keeps module diagnostic levels independent from the instance level" do
    received = []
    instance = Featurevisor.create_featurevisor(
      log_level: "fatal",
      modules: [
        {
          name: "observer",
          setup: lambda do |api|
            api[:on_diagnostic].call(
              ->(diagnostic) { received << diagnostic },
              log_level: "debug"
            )
          end
        }
      ]
    )

    instance.is_enabled("missing")

    diagnostic = received.find { |item| item[:code] == "feature_not_found" }
    expect(diagnostic).not_to be_nil
    expect(diagnostic[:details]).to include(
      featureKey: "missing",
      reason: "feature_not_found"
    )
    expect(diagnostic[:details][:evaluation]).to include(
      featureKey: "missing",
      reason: "feature_not_found"
    )
  end

  it "normalizes condition match diagnostics without nesting details" do
    diagnostics = []
    instance = Featurevisor.create_featurevisor(
      log_level: "debug",
      on_diagnostic: ->(diagnostic) { diagnostics << diagnostic }
    )
    error = ArgumentError.new("invalid semver")

    instance.send(
      :handle_evaluation_diagnostic,
      "warn",
      "invalid semver",
      {
        code: "condition_match_error",
        error: error,
        details: {
          condition: { attribute: "version" },
          context: { version: "invalid" }
        }
      }
    )

    diagnostic = diagnostics.last
    expect(diagnostic[:code]).to eq("condition_match_error")
    expect(diagnostic[:originalError]).to equal(error)
    expect(diagnostic[:details]).to include(
      condition: { attribute: "version" },
      context: { version: "invalid" }
    )
    expect(diagnostic[:details]).not_to have_key(:details)
  end

  it "should isolate diagnostic handler failures" do
    sdk = nil

    expect {
      sdk = Featurevisor.create_featurevisor(
        on_diagnostic: ->(_diagnostic) { raise "handler failed" }
      )
      sdk.is_enabled("missing", {})
      sdk.close
    }.not_to raise_error
  end

  describe "get_value_by_type" do
    let(:sdk) do
      Featurevisor.create_featurevisor(
        datafile: {
          schemaVersion: "2",
          revision: "1.0",
          features: {},
          segments: {}
        }
      )
    end

    it "returns nil for type mismatch" do
      expect(sdk.send(:get_value_by_type, 1, "string")).to be_nil
    end

    it "returns string as is for string type" do
      expect(sdk.send(:get_value_by_type, "1", "string")).to eq("1")
    end

    it "returns booleans only for boolean type" do
      expect(sdk.send(:get_value_by_type, true, "boolean")).to be true
      expect(sdk.send(:get_value_by_type, false, "boolean")).to be false
      expect(sdk.send(:get_value_by_type, "true", "boolean")).to be_nil
    end

    it "returns object value for object type" do
      expect(sdk.send(:get_value_by_type, { a: 1, b: 2 }, "object")).to eq({ a: 1, b: 2 })
    end

    it "returns value as is for json type" do
      json = JSON.generate({ a: 1, b: 2 })
      expect(sdk.send(:get_value_by_type, json, "json")).to eq(json)
    end

    it "returns array value for array type" do
      expect(sdk.send(:get_value_by_type, %w[1 2 3], "array")).to eq(%w[1 2 3])
    end

    it "returns integers only for integer type" do
      expect(sdk.send(:get_value_by_type, 1, "integer")).to eq(1)
      expect(sdk.send(:get_value_by_type, "1", "integer")).to be_nil
    end

    it "returns finite numbers only for number type" do
      expect(sdk.send(:get_value_by_type, 1.1, "number")).to eq(1.1)
      expect(sdk.send(:get_value_by_type, "1.1", "number")).to be_nil
    end

    it "returns nil when value is nil" do
      expect(sdk.send(:get_value_by_type, nil, "string")).to be_nil
    end

    it "returns nil for unsupported value with string type" do
      expect(sdk.send(:get_value_by_type, -> {}, "string")).to be_nil
    end
  end
end
