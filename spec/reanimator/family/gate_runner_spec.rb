# frozen_string_literal: true

RSpec.describe Reanimator::Family::GateRunner do
  def family_with(check:, downstream_files: {"lib/x.rb" => "x"}, downstream_path: :fixture)
    upstream, downstream = make_portfolio({"widget" => {"lib/w.rb" => "x"}, "widget-examples" => downstream_files})
    path = (downstream_path == :fixture) ? downstream : downstream_path

    edge = Reanimator::Relationship.new(from: "widget-examples", to: "widget", type: :compatibility_suite)
    Reanimator::Family.new(
      id: :widget,
      members: [
        Reanimator::Family::Member.new("widget", :library, upstream),
        Reanimator::Family::Member.new("widget-examples", :compatibility_suite, path)
      ],
      gates: [Reanimator::Family::Gate.new(on: "widget", requires_repository: "widget-examples", check: check)],
      relationships: [edge]
    )
  end

  it "plans rather than runs by default" do
    result = described_class.new(family_with(check: "true")).run.first
    expect(result.status).to eq(:planned)
    expect(result.detail).to include("Would run true in widget-examples")
  end

  it "verifies a downstream check that passes" do
    result = described_class.new(family_with(check: "true"), execute: true).run.first
    expect(result).to be_verified
    expect(result.detail).to include("passed in widget-examples")
  end

  it "names the exact edge that broke, not just the repository" do
    result = described_class.new(family_with(check: "false"), execute: true).run.first
    expect(result).to be_failed
    expect(result.edge).to eq("widget -> widget-examples (compatibility suite)")
  end

  it "runs the downstream check in a disposable copy, never its working tree" do
    _upstream, downstream = make_portfolio({"widget" => {}, "widget-examples" => {"lib/x.rb" => "x"}})
    family = family_with(check: "touch sentinel.txt", downstream_path: downstream)

    expect(described_class.new(family, execute: true).run.first).to be_verified
    expect(File.exist?(File.join(downstream, "sentinel.txt"))).to be(false)
  end

  it "tells the confinement which checkout the downstream copy came from" do
    backend = confine_with
    _upstream, downstream = make_portfolio({"widget" => {}, "widget-examples" => {"lib/x.rb" => "x"}})

    described_class.new(family_with(check: "true", downstream_path: downstream), execute: true).run
    expect(backend.calls.first[:origin]).to eq(downstream)
  end

  it "leaves a member's declared secret out of the copy its check runs in" do
    confine_with
    _upstream, downstream = make_portfolio({"widget" => {}, "widget-examples" => {"master.key" => "K"}})
    File.write(File.join(downstream, ".reanimator.yml"), "version: 1\nintent: maintain\nprofile: generic\n" \
      "security:\n  secrets:\n    paths: [#{downstream}/master.key]\n")

    expect(described_class.new(family_with(check: "test ! -e master.key", downstream_path: downstream), execute: true).run.first).to be_verified
    expect(File.exist?(File.join(downstream, "master.key"))).to be(true)
  end

  it "gives a confined check the member's links that lead out, and an unconfined one none" do
    _upstream, downstream = make_portfolio({"widget" => {}, "widget-examples" => {"x" => ""}})
    File.symlink("/etc", File.join(downstream, "out"))
    run = -> { described_class.new(family_with(check: "test -L out", downstream_path: downstream), execute: true).run.first }
    confine_with
    expect(run.call).to be_verified
    unconfinable
    expect(run.call).to be_failed
  end

  it "says how a check that ran was held, and nothing of one that did not" do
    unconfinable("no namespaces here")
    family = family_with(check: "true")
    report = ->(**options) { Reanimator::Reports::FamilyGates.new(family, described_class.new(family, **options).run).render }

    expect(report.call(execute: true)).to match(/^Mode: executed .*not confined \(no namespaces here\)/)
    expect(report.call).not_to include("Mode:")
    expect(described_class.new(family, execute: true).run.first.to_h[:mode]).to include("not confined")
  end

  # Review of #34, round 4.
  it "leaves a copy that something may still write to, and says where a check failed" do
    allow(Reanimator.logger).to receive(:warn)
    left = nil
    allow(Reanimator::Isolation).to receive(:copy).and_wrap_original do |copy, *args, **options, &block|
      copy.call(*args, **options) { |workspace| block.call(left = workspace) }
    end
    hold = ->(kept) { allow(Reanimator::Confinement).to receive(:proof).and_return(Reanimator::Confinement::Proof.new(backend: ConfinementStub::HoldingBackend.new([], kept: kept))) }

    hold.call(false)
    expect(described_class.new(family_with(check: "true"), execute: true).run.first.status).to eq(:error)
    expect(File.directory?(left)).to be(true)
    FileUtils.remove_entry(left)

    hold.call(true)
    Reanimator.configuration.allow_unconfined = false
    result = described_class.new(family_with(check: "false"), execute: true).run.first
    expect(result.detail).to eq("false failed in widget-examples, in the stand-in VM, which may be why.")
    expect(File.exist?(left)).to be(false)
  end

  it "refuses to run a strict member's check when egress cannot be enforced" do
    allow(Reanimator::EgressControl).to receive(:namespace_prefix).and_return(nil)
    strict = "version: 1\nintent: maintain\nprofile: generic\nsecurity:\n  posture: strict\n"
    family = family_with(check: "true", downstream_files: {".reanimator.yml" => strict})

    result = described_class.new(family, execute: true).run.first
    expect(result.status).to eq(:skipped)
    expect(result.detail).to include("Not run in widget-examples: the strict posture requires denied network egress")
  end

  it "refuses a strict member's check when confinement cannot be proven, though egress can be denied" do
    allow(Reanimator::EgressControl).to receive(:namespace_prefix).and_return(%w[env])
    unconfinable("unprivileged user namespaces are unavailable")
    strict = "version: 1\nintent: maintain\nprofile: generic\nsecurity:\n  posture: strict\n"
    family = family_with(check: "true", downstream_files: {".reanimator.yml" => strict})

    result = described_class.new(family, execute: true).run.first
    expect(result.status).to eq(:skipped)
    expect(result.detail).to include("the strict posture requires checks confined to their workspace")
  end

  it "reads a downstream check that met a resource limit as unresolved, not as the edge breaking" do
    family = family_with(check: "echo 'Errno::EMFILE: Too many open files'; exit 1")

    result = described_class.new(family, execute: true).run.first
    expect(result.status).to eq(:error)
    expect(result).to be_unresolved
    expect(result.detail).to include("open files limit").and include("security.limits.open_files")
  end

  it "falls back to the downstream member's own smoke script" do
    family = family_with(check: nil, downstream_files: {"bin/smoke" => "#!/bin/sh\nexit 0\n"})
    expect(described_class.new(family).run.first.detail).to include("Would run bin/smoke")
  end

  it "reports missing evidence when the edge has nothing to prove it" do
    family = family_with(check: nil, downstream_files: {"README.md" => "just docs"})
    result = described_class.new(family).run.first
    expect(result.status).to eq(:missing_evidence)
    expect(result.detail).to include("unverifiable")
  end

  it "reports missing evidence when the downstream member has no local checkout" do
    family = family_with(check: "true", downstream_path: nil)
    expect(described_class.new(family).run.first.detail).to include("No local checkout")
  end
end
