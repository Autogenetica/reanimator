# frozen_string_literal: true

RSpec.describe Reanimator::ContractFile do
  it "loads the minimal declaration from a repository" do
    root = make_repo(files: {".reanimator.yml" => "version: 1\nintent: maintain\nprofile: ruby-gem\n"})
    file = described_class.load(root)

    expect(file.version).to eq(1)
    expect(file.intent).to eq(:maintain)
    expect(file.profile).to eq(:"ruby-gem")
  end

  it "refuses a contract linked from outside the repository, and reads one linked within it" do
    outside = File.join(make_repo, "contract.yml")
    File.write(outside, "version: 1\nintent: retire\n")
    linked_out = make_repo
    File.symlink(outside, File.join(linked_out, ".reanimator.yml"))
    expect { described_class.load(linked_out) }.to raise_error(Reanimator::ContractError, /leads outside/)

    within = make_repo(files: {"config/reanimator.yml" => "version: 1\nintent: retire\n"})
    File.symlink("config/reanimator.yml", File.join(within, ".reanimator.yml"))
    expect(described_class.load(within).intent).to eq(:retire)
  end

  it "returns nil when no contract file is present" do
    expect(described_class.load(make_repo)).to be_nil
  end

  it "round-trips a contract hash without semantic loss" do
    original = {
      version: 1, intent: :maintain, profile: :"rails-app",
      autonomy: {observe: :automatic, merge: :disabled},
      acceptance: {checks: [{id: :tests, run: "bin/rails test", required: true}]}
    }

    reparsed = described_class.new(YAML.safe_load(described_class.dump(original)))

    expect(reparsed.intent).to eq(:maintain)
    expect(reparsed.profile).to eq(:"rails-app")
    expect(reparsed.autonomy).to eq(observe: "automatic", merge: "disabled")
    expect(reparsed.acceptance[:checks].first).to include(id: "tests", run: "bin/rails test")
  end

  it "raises a clear error on invalid intent" do
    root = make_repo(files: {".reanimator.yml" => "version: 1\nintent: destroy\n"})
    expect { described_class.load(root) }.to raise_error(Reanimator::ContractError, /destroy/)
  end

  it "raises a clear error on malformed YAML" do
    root = make_repo(files: {".reanimator.yml" => "version: 1\nintent: [unterminated\n"})
    expect { described_class.load(root) }.to raise_error(Reanimator::ContractError, /valid YAML/)
  end

  it "parses waivers, including a bare date expiry" do
    root = make_repo(files: {".reanimator.yml" => <<~YAML})
      version: 1
      intent: maintain
      waivers:
        - target: boot
          reason: "hardware unavailable on hosted runners"
          expires: 2030-12-31
    YAML
    waiver = described_class.load(root).waivers.first
    expect(waiver[:target]).to eq("boot")
    expect(waiver[:reason]).to match(/hardware/)
    expect(waiver[:expires]).to be_a(Date)
  end
  describe "a malformed waiver or check" do
    def load_contract(yaml)
      described_class.load(make_repo(files: {".reanimator.yml" => "version: 1\nintent: maintain\n#{yaml}"}))
    end

    def rejects(yaml, message)
      expect { load_contract(yaml) }.to raise_error(Reanimator::ContractError, message)
    end

    it "names the key a waiver used instead of target" do
      rejects(<<~YAML, /Waiver 2 has no target; name the acceptance criterion it waives with `target:`.*`criterion: boot`/)
        waivers:
          - target: tests
            reason: fine
          - criterion: boot
            reason: hardware unavailable
      YAML
      rejects("waivers:\n  - check:\n    reason: x\n", /It says `check: nil`/)
      rejects(<<~YAML, /Waiver 1 has no target.*`check: boot`/)
        waivers:
          - check: boot
            reason: hardware unavailable
      YAML
    end

    it "refuses a waiver whose target is not a criterion name" do
      rejects("waivers:\n  - target: 5\n    reason: x\n", /Waiver 1 has target 5/)
      rejects("waivers:\n  - target: \"\"\n    reason: x\n", /Waiver 1 has no target/)
    end

    it "refuses waivers that are not a list of mappings" do
      rejects("waivers:\n  - boot\n", /Waiver 1 must be a mapping/)
      rejects("waivers:\n  target: boot\n  reason: x\n", /waivers must be a list/)
    end

    it "refuses a waiver whose expiry is not a single date" do
      rejects("waivers:\n  - target: tests\n    reason: x\n    expires: [2020-01-01, 2999-01-01]\n", /Waiver 1 has a list for expires; give a single date/)
      rejects("waivers:\n  - target: tests\n    reason: x\n    expires: {date: 2030-12-31}\n", /Waiver 1 has a mapping for expires; give a single date/)
    end

    it "refuses a check whose evaluator is not a name" do
      rejects(<<~YAML, /Check smoke has evaluator 5; name one such as `evaluator: command`/)
        acceptance:
          checks:
            - id: smoke
              run: "true"
              evaluator: 5
      YAML
      rejects("acceptance:\n  checks:\n    - id: smoke\n      evaluator: [command]\n", /Check smoke has evaluator \["command"\]/)
    end

    it "refuses a check whose id, command, or risk class has the wrong shape" do
      rejects("acceptance:\n  checks:\n    - id: 5\n      run: \"true\"\n", /Check 1 has id 5/)
      rejects("acceptance:\n  checks:\n    - id: \" \"\n      run: \"true\"\n", /Check 1 has id " "/)
      rejects("acceptance:\n  checks:\n    - id: smoke\n      run: [bundle, exec, rspec]\n", /Check smoke has run .*single string/)
      rejects("acceptance:\n  checks:\n    - id: smoke\n      run: \"true\"\n      risk_class: 3\n", /Check smoke has risk_class 3/)
    end

    it "refuses a required flag that is not true or false, rather than reading a blank as optional" do
      rejects("acceptance:\n  checks:\n    - id: smoke\n      run: \"false\"\n      required:\n", /Check smoke has required nil; use `required: true` or `required: false`/)
      rejects("acceptance:\n  checks:\n    - id: smoke\n      run: \"false\"\n      required: \"no\"\n", /Check smoke has required "no"/)
    end

    it "refuses acceptance checks that are not a list of mappings" do
      rejects("acceptance:\n  checks:\n    - bundle exec rspec\n", /Check 1 must be a mapping/)
      rejects("acceptance:\n  checks:\n    id: smoke\n    run: \"true\"\n", /acceptance checks must be a list/)
      rejects("acceptance:\n  - id: smoke\n", /acceptance must be a mapping/)
    end

    it "still reads well-formed waivers and checks" do
      contract = load_contract(<<~YAML)
        acceptance:
          checks:
            - id: smoke
              run: "true"
              evaluator: command
              required: false
              risk_class: low
        waivers:
          - id: smoke
            reason: legacy alias for target
            expires: 2999-01-01
      YAML
      expect(contract.acceptance[:checks].size).to eq(1)
      expect(contract.waivers.size).to eq(1)
    end
    it "refuses a check id declared twice, so a later entry cannot quietly replace an earlier one" do
      rejects(<<~YAML, /Check smoke is declared twice \(checks 1 and 2\)/)
        acceptance:
          checks:
            - id: smoke
              run: "true"
            - id: smoke
              run: "false"
              required: false
      YAML
    end

    it "refuses two waivers for one criterion, so which one applies is never a matter of order" do
      rejects(<<~YAML, /Waiver 2 waives smoke, which waiver 1 already waives/)
        waivers:
          - target: smoke
            reason: lapsed
            expires: 2000-01-01
          - id: smoke
            reason: open-ended
      YAML
    end
  end

  describe "YAML the contract cannot hold" do
    def rejects(yaml, message)
      root = make_repo(files: {".reanimator.yml" => "version: 1\n#{yaml}"})
      expect { described_class.load(root) }.to raise_error(Reanimator::ContractError, message)
    end

    it "names a Ruby symbol and how to write it as a plain string" do
      rejects("acceptance:\n  checks:\n    - id: smoke\n      evaluator: :command\n",
        /\.reanimator\.yml uses a Ruby symbol \(:command\) on line 5; write it as a plain string: command/)
    end

    it "refuses other Ruby-specific tags in one line" do
      rejects("intent: !ruby/object:Object {}\n", /\.reanimator\.yml asks YAML to build a Ruby object \(Object\)/)
      # A quoted or !!str-tagged ":maintain" is a string, so it is not the value to blame.
      rejects("profile: \":maintain\"\nintent: !ruby/object:Object {}\n", /build a Ruby object \(Object\)/)
      rejects("profile: !!str :maintain\nintent: !ruby/object:Object {}\n", /build a Ruby object \(Object\)/)
    end

    it "refuses anchors and aliases in one line" do
      rejects("defaults: &d\n  run: \"true\"\nacceptance:\n  checks:\n    - id: smoke\n      <<: *d\n",
        /\.reanimator\.yml uses a YAML alias; write each value out in full/)
    end

    it "names a key YAML did not read as a name and suggests quoting it" do
      rejects("notifications:\n  on: failure\n", /key true under notifications,.*quote it/)
      rejects("acceptance:\n  checks:\n    - id: smoke\n      2: x\n", /key 2 under acceptance\.checks/)
    end
  end
end
