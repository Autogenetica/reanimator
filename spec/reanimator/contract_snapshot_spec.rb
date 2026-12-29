# frozen_string_literal: true

RSpec.describe Reanimator::ContractSnapshot do
  def contract_for(files)
    Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(make_repo(files: files))).resolve
  end

  it "captures what a repository is required to prove" do
    snapshot = described_class.of(contract_for(
      ".reanimator.yml" => <<~YAML,
        version: 1
        intent: maintain
        profile: generic
        acceptance:
          checks:
            - id: must
              claim: "the invariant holds"
              run: "true"
              required: true
        waivers:
          - target: must
            reason: "tracked in TICKET-1"
            expires: 2999-01-01
      YAML
      "README.md" => "# widget"
    ))

    expect(snapshot.intent).to eq(:maintain)
    expect(snapshot.profile).to eq(:generic)
    expect(snapshot.criterion_ids).to include(:must)
    expect(snapshot.criterion(:must)).to include(run: "true", required: true)
    expect(snapshot.waiver_targets).to eq([:must])
  end

  # Section 06 names a removed security gate and a narrowed runtime matrix as
  # policy changes, and both live in discovered evidence rather than in the
  # declared file - so the snapshot has to carry evidence, not just declaration.
  it "captures discovered evidence, not only the declared contract" do
    snapshot = described_class.of(contract_for(
      "widget.gemspec" => <<~RUBY,
        Gem::Specification.new do |spec|
          spec.name = "widget"
          spec.version = "0.1.0"
          spec.required_ruby_version = ">= 3.1.0"
        end
      RUBY
      ".github/workflows/ci.yml" => <<~YAML,
        name: CI
        on: [push]
        jobs:
          test:
            strategy:
              matrix:
                ruby: ["3.2", "3.3"]
            steps:
              - uses: actions/checkout@v4
      YAML
      ".github/dependabot.yml" => "version: 2\nupdates: []\n"
    ))

    expect(snapshot.support_matrix).to eq(%w[3.2 3.3])
    expect(snapshot.security_controls).to include(:dependabot)
  end

  it "round-trips through JSON without losing its types" do
    original = described_class.of(contract_for(".reanimator.yml" => "version: 1\nintent: preserve\nprofile: generic\n"))
    restored = described_class.from_h(JSON.parse(original.to_json))

    expect(restored.intent).to eq(:preserve)
    expect(restored.profile).to eq(original.profile)
    expect(restored.criterion_ids).to eq(original.criterion_ids)
    expect(restored.autonomy).to eq(original.autonomy)
    expect(restored.to_h).to eq(original.to_h)
  end

  it "reads a recorded snapshot from disk" do
    snapshot = described_class.of(contract_for("README.md" => "# widget"))
    path = File.join(make_repo, "snapshot.json")
    File.write(path, snapshot.to_json)

    expect(described_class.load(path).repository).to eq(snapshot.repository)
  end

  # A snapshot file is ordinary input: anything on the machine can write it,
  # and a maintainer can point --since at the wrong path. Every one of these
  # used to escape as a raw TypeError, NoMethodError, or Errno backtrace.
  it "refuses a file that is valid JSON but is not a snapshot" do
    dir = make_repo
    {"array.json" => "[1,2,3]", "number.json" => "123", "null.json" => "null",
     "object.json" => '{"something": "else"}'}.each do |name, contents|
      path = File.join(dir, name)
      File.write(path, contents)
      expect { described_class.load(path) }
        .to raise_error(Reanimator::ContractError, /not a contract snapshot/), "loading #{name}"
    end
  end

  it "refuses a path that cannot be read as a file" do
    expect { described_class.load(make_repo) }
      .to raise_error(Reanimator::ContractError, /Could not read the contract snapshot/)
  end

  # "What was true then" stops being trustworthy the moment anyone can edit it,
  # and a bare freeze leaves the recorded collections writable.
  it "cannot be edited after it is recorded" do
    snapshot = described_class.of(contract_for(".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\n"))

    expect { snapshot.protected_paths << "anything" }.to raise_error(FrozenError)
    expect { snapshot.criteria.first[:required] = false }.to raise_error(FrozenError)
    expect { snapshot.support_matrix << "9.9" }.to raise_error(FrozenError)
    expect { snapshot.autonomy[:repair] = :automatic }.to raise_error(FrozenError)
    expect { snapshot.repository << "!" }.to raise_error(FrozenError)
  end

  it "does not freeze the contract it was recorded from" do
    contract = contract_for("README.md" => "# widget")
    described_class.of(contract)

    expect { contract.protected_paths << "config/**" }.not_to raise_error
  end

  it "refuses a missing or unreadable snapshot rather than comparing against nothing" do
    missing = File.join(make_repo, "absent.json")
    expect { described_class.load(missing) }.to raise_error(Reanimator::ContractError, /No contract snapshot/)

    garbage = File.join(make_repo, "garbage.json")
    File.write(garbage, "not json at all")
    expect { described_class.load(garbage) }.to raise_error(Reanimator::ContractError, /not a valid/)
  end

  it "records what a contract hides from executed checks and the limits it changes, and only those" do
    yaml = "version: 1\nintent: maintain\nprofile: generic\nsecurity:\n  secrets:\n    paths: [\"~/.aws\"]\n" \
      "    env: [AWS_PROFILE]\n  limits:\n    processes: 256\n"
    snapshot = described_class.of(contract_for(".reanimator.yml" => yaml))
    restored = described_class.from_h(JSON.parse(snapshot.to_json))

    expect([restored.secret_paths, restored.secret_env, restored.limits]).to eq([["~/.aws"], ["AWS_PROFILE"], {processes: 256}])
    expect(described_class.of(contract_for("README.md" => "# x")).to_h).not_to include(:secret_paths, :secret_env, :limits)
  end

  # Review of #33, round 2: a malformed limits field crashed drift with a trace.
  it "refuses malformed limits as a contract error, not a crash" do
    base = described_class.of(contract_for("README.md" => "# x")).to_h.transform_keys(&:to_s)
    [{"limits" => "x"}, {"limits" => {"memory_mb" => "huge"}}, {"limits" => {"memory_mb" => nil}},
      {"limits" => {"cores" => 2}}, {"secret_paths" => "~/.aws"}].each do |bad|
      expect { described_class.from_h(base.merge(bad)) }
        .to raise_error(Reanimator::ContractError, /not a valid contract snapshot/)
    end
  end

  it "keeps what an inspection inspects, and refuses a record that does not say whether a check was required" do
    root = make_repo(files: {".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\nacceptance:\n  checks:\n    - {id: doc, claim: c, evaluator: documentation_check, target: DESIGN}\n    - {claim: d, run: x}\n"})
    recorded = JSON.parse(Reanimator.snapshot(root).to_json)
    expect(described_class.from_h(recorded).criterion(:doc)[:target]).to eq("DESIGN")
    expect(recorded["criteria"].map { |c| c["id"] }).to include("declared-2")
    expect(Reanimator.snapshot(root).criterion_ids).to eq(described_class.from_h(recorded).criterion_ids)

    # A repository can hold a check of that name already.
    File.write(File.join(root, ".reanimator.yml"), File.read(File.join(root, ".reanimator.yml")).sub("id: doc", "id: declared-2"))
    expect(Reanimator.snapshot(root).criterion_ids.grep(/declared/)).to eq(%i[declared-2 declared-2-unnamed])

    [nil, "yes"].each do |required|
      damaged = recorded.merge("criteria" => [recorded["criteria"].first.merge("required" => required)])
      expect { described_class.from_h(damaged) }.to raise_error(Reanimator::ContractError, /does not say whether .* was required.*Delete it, then run `reanimator drift --record`/)
    end
  end

  it "records what is inspected, not how the target was written" do
    inspected = ->(evaluator, target = nil) { Reanimator::AcceptanceCriterion.new(id: :a, claim: "c", evaluator: evaluator, run: "x", target: target).inspected }
    expect([inspected[:documentation_check], inspected[:documentation_check, "README"]]).to eq(%w[README README])
    expect([inspected[:command], inspected[:command, "README"], inspected[:http_smoke, "/up"]]).to eq([nil, nil, "/up"])
    expect(inspected[:documentation_check, "\xC3\xA9".b]).to eq("é")
  end
end
