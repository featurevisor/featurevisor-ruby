require "featurevisor"
require "json"

# datafile_set details are worked out only when a listener or an info
# diagnostic receiver reads them, as in JavaScript.
RSpec.describe "Featurevisor datafile_set details" do
  def datafile(revision, country = "nl", **extra)
    JSON.generate({
      schemaVersion: "4",
      revision: revision,
      segments: {
        netherlands: { conditions: { attribute: "country", operator: "equals", value: country } },
        benelux: { conditions: ["netherlands"] }
      },
      features: {
        checkout: { hash: "checkout-1", bucketBy: "userId", conditions: "benelux",
                    traffic: [{ key: "all", conditions: "*", percentage: 100_000 }] },
        payments: { hash: "payments-1", bucketBy: "userId", conditions: { feature: "checkout" },
                    traffic: [{ key: "all", conditions: "*", percentage: 100_000 }] },
        simple: { hash: "simple-1", bucketBy: "userId", traffic: [{ key: "all", conditions: "*", percentage: 100_000 }] }
      },
      variables: {}
    }.merge(extra))
  end

  # Whether the instance kept a dependency index, the work a skipped update leaves out.
  def keeps_index(f)
    !f.instance_variable_get(:@datafile).dependency_index.nil?
  end

  def sorted(details)
    details.merge(%i[features variables segments].to_h { |key| [key, details[key].map(&:to_s).sort] })
  end

  it "applies an update nobody reads, and reports nothing" do
    diagnostics = []
    f = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: "warn",
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
    context = { userId: "user-4", country: "be" }
    expect(f.is_enabled("payments", context)).to be(false)
    expect(f.set_datafile(datafile("2", "be"))).to be(true)
    expect(f.set_datafile(datafile("3", "be", features: {}))).to be(true)
    expect(f.is_enabled("payments", context)).to be(true)
    expect(f.get_revision).to eq("3")
    expect(diagnostics).to eq([])
    expect(keeps_index(f)).to be(false)
  end

  it "gives a late listener what a fresh instance would" do
    quiet = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: "fatal")
    listening = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: "fatal")
    always = []
    listening.on("datafile_set") { |details| always << details }
    [quiet, listening].each do |f|
      f.set_datafile(datafile("2", "de"))
      f.set_datafile(datafile("3", "be"), true)
      f.set_datafile(datafile("4", "be", segments: {}, features: {}))
    end
    late = []
    quiet.on("datafile_set") { |details| late << details }
    [quiet, listening].each { |f| f.set_datafile(datafile("5", "lu")) }
    expect(late.length).to eq(1)
    expect(sorted(late[0])).to eq(sorted(always.last))
    expect(sorted(late[0])[:features]).to eq(%w[checkout payments])
    expect(sorted(late[0])[:segments]).to eq(%w[netherlands])
  end

  it "brings the diagnostic back after set_log_level info" do
    diagnostics = []
    f = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: "warn",
                                         on_diagnostic: ->(diagnostic) { diagnostics << diagnostic })
    f.set_datafile(datafile("2", "de"))
    f.set_log_level("info")
    f.set_datafile(datafile("3", "be"))
    expect(diagnostics.map { |diagnostic| diagnostic[:code] }).to eq(["datafile_set"])
    expect(diagnostics[0][:details][:previousRevision]).to eq("2")
    expect(diagnostics[0][:details][:features].map(&:to_s).sort).to eq(%w[checkout payments])
  end

  it "counts a child's listener and module subscriptions at info" do
    f = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: "fatal")
    child = f.spawn(country: "be")
    events = []
    stop = child.on("datafile_set") { |details| events << details }
    f.set_datafile(datafile("2", "be"))
    expect(events.length).to eq(1)
    expect(keeps_index(f)).to be(true)
    stop.call
    f.set_datafile(datafile("3", "de"))
    expect(events.length).to eq(1)
    expect(keeps_index(f)).to be(false)

    api = nil
    f.add_module(name: "details-test", setup: ->(module_api) { api = module_api })
    warn = []
    info = []
    stop_warn = api[:on_diagnostic].call(->(diagnostic) { warn << diagnostic }, { log_level: "warn" })
    f.set_datafile(datafile("4", "be"))
    expect(warn).to eq([])
    expect(keeps_index(f)).to be(false)
    stop_info = api[:on_diagnostic].call(->(diagnostic) { info << diagnostic }, { log_level: "info" })
    f.set_datafile(datafile("5", "de"))
    expect(info.map { |diagnostic| diagnostic[:code] }).to eq(["datafile_set"])
    expect(keeps_index(f)).to be(true)
    stop_info.call
    stop_warn.call
    f.set_datafile(datafile("6", "be"))
    expect(info.length).to eq(1)
    expect(keeps_index(f)).to be(false)
  end
end
