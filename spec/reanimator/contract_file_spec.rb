# frozen_string_literal: true

require "open3"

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
      rejects("waivers:\n  - target: tests\n    reason: x\n    expires: march\n", /Waiver 1 has expires march, which is not a date; give one such as `expires: 2030-12-31`/)
      rejects("waivers:\n  - target: tests\n    reason: x\n    expires: 2030-02-30\n", /Waiver 1 has expires 2030-02-30, which is not a date/)
      rejects("waivers:\n  - target: tests\n    reason: x\n    expires: 20301231\n", /Waiver 1 has expires 20301231, which is not a date/)
      rejects("waivers:\n  - target: tests\n    reason: x\n    expires: \"until 2030-01-01\"\n", /Waiver 1 has expires until 2030-01-01, which is not a date/)
      rejects("waivers:\n  - target: tests\n    reason: x\n    expires: \"2030-01-01 10:00:00 +0200\"\n", /Waiver 1 has expires 2030-01-01 10:00:00 \+0200, which is not a date/)
    end

    it "refuses a check whose evaluator is not a name" do
      rejects("acceptance:\n  checks:\n    - id: smoke\n      evaluator:\n", /Check smoke has evaluator nil/)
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
      rejects("acceptance:\n  checks:\n    - id: smoke\n      risk_class:\n", /Check smoke has risk_class nil/)
      rejects("acceptance:\n  checks:\n    - id: smoke\n      run: \"\"\n", /Check smoke has a blank run/)
      rejects("acceptance:\n  checks:\n    - id: smoke\n      run: \"   \"\n", /Check smoke has a blank run/)
      rejects("acceptance:\n  checks:\n    - id: s\n      evaluator: security_evidence\n      target: 5\n", /Check s has target 5/)
      rejects("acceptance:\n  checks:\n    - id: s\n      evaluator: security_evidence\n      target: [a]\n", /Check s has target \["a"\]/)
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
      two_unnamed = load_contract("acceptance:\n  checks:\n    - run: \"true\"\n    - run: \"false\"\n")
      expect(two_unnamed.acceptance[:checks].size).to eq(2)
      expect(load_contract("waivers:\n  - target: tests\n    reason: x\n    expires: \"2030-12-31T12:00:00Z\"\n").waivers.size).to eq(1)
      expect(load_contract("waivers:\n  - target: tests\n    reason: x\n    expires: \"2030-01-01\"\n").waivers.size).to eq(1)
      expect(load_contract("waivers:\n  - target: tests\n    reason: x\n    expires: 2030-12-31 12:00:00 Z\n").waivers.first[:expires]).to be_a(Time)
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
      rejects("acceptance:\n  checks:\n    - id: smoke\n      run: ::foo\n", /uses a Ruby symbol \(::foo\) on line 5; quote it: "::foo"/)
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
      rejects("on: failure\n", /key true at the top level,.*quote it/)
      rejects("acceptance:\n  checks:\n    - id: smoke\n      2: x\n", /key 2 under acceptance\.checks/)
    end
  end

  describe "the top level" do
    def rejects(yaml, message)
      root = make_repo(files: {".reanimator.yml" => yaml})
      expect { described_class.load(root) }.to raise_error(Reanimator::ContractError, message)
    end

    # Review of 0.4.0, round 4: an editor's UTF-16 stopped a whole portfolio.
    it "must be text it can read, or it alone is refused" do
      utf16 = "\uFEFFversion: 1\n".encode("UTF-16LE")
      good, bad = make_portfolio({"good" => {"README.md" => "x"}, "bad" => {"README.md" => "x"}})
      File.binwrite(File.join(bad, ".reanimator.yml"), utf16)

      expect { described_class.load(bad) }.to raise_error(Reanimator::ContractError, /could not be read .*save it as UTF-8/)
      drift = Reanimator.portfolio_drift([good, bad])
      expect(drift.failed.map(&:name)).to eq(["bad"])
    end

    it "must be a mapping" do
      rejects("- a\n", /\.reanimator\.yml must be a mapping of settings such as `intent: maintain`, got a list/)
      rejects("hello\n", /\.reanimator\.yml must be a mapping .*got "hello"/)
    end

    it "names intent and profile as words" do
      rejects("version: 1\nintent: 5\n", /intent is 5; name one such as `intent: maintain`/)
      rejects("version: 1\nprofile: [a]\n", /profile is \["a"\]; name one such as `profile: ruby-gem`/)
    end

    it "needs a mapping for each section that holds settings" do
      rejects("version: 1\nsecurity: strict\n", /security must be a mapping such as `security: \{posture: strict\}`, got "strict"/)
      rejects("version: 1\nautonomy: [a]\n", /autonomy must be a mapping/)
      %w[agents upgrades notifications family].each do |section|
        rejects("version: 1\n#{section}: x\n", /#{section} must be a mapping/)
      end
    end

    it "needs names inside those sections where they are read as names" do
      rejects("version: 1\nsecurity:\n  posture: 5\n", /security posture is 5; name one such as `posture: strict`/)
      rejects("version: 1\nautonomy:\n  merge: [a]\n", /autonomy merge is \["a"\]; name a level such as `merge: disabled`/)
      rejects("version: 1\nfamily:\n  id: 5\n", /family id is 5/)
      rejects("version: 1\nfamily:\n  id: widgets\n  role: [a]\n", /family role is \["a"\]/)
    end

    it "needs protected paths to be a list of paths" do
      rejects("version: 1\nacceptance:\n  protected_paths: [5]\n", /protected path 5 is not a path/)
      rejects("version: 1\nacceptance:\n  protected_paths: {a: b}\n", /protected_paths must be a list of paths/)
    end

    it "still reads a well-formed file with every section" do
      file = described_class.load(make_repo(files: {".reanimator.yml" => <<~YAML}))
        version: 1
        intent: maintain
        profile: ruby-gem
        security: {posture: strict}
        autonomy: {merge: disabled}
        agents: {}
        upgrades: {}
        notifications: {}
        family: {id: widgets, role: member}
        acceptance:
          protected_paths: [config/secrets.yml]
      YAML
      expect(file.security).to eq(posture: "strict")
      one_path = described_class.load(make_repo(files: {".reanimator.yml" => "version: 1\nacceptance:\n  protected_paths: config/secrets.yml\n"}))
      expect(one_path.acceptance[:protected_paths]).to eq("config/secrets.yml")
    end
  end

  # In-process specs have every stdlib the suite ever loaded, so a missing
  # require only shows in a fresh process running the command that reads the
  # contract and nothing else.
  describe "read by a fresh CLI process" do
    def contract_command(yaml)
      root = make_repo(files: {".reanimator.yml" => "version: 1\n#{yaml}"})
      exe = File.expand_path("../../exe/reanimator", __dir__)
      Open3.capture3({"GITHUB_ACTIONS" => nil, "GITHUB_STEP_SUMMARY" => nil}, RbConfig.ruby,
        "-I", File.expand_path("../../lib", __dir__), exe, "contract", root)
    end

    it "reads an ISO 8601 expiry with an offset and refuses a word, without a crash" do
      _out, err, status = contract_command("waivers:\n  - target: tests\n    reason: x\n    expires: \"2030-01-01T10:00:00+02:00\"\n")
      expect([err, status.exitstatus]).to eq(["", 0])

      _out, err, status = contract_command("waivers:\n  - target: tests\n    reason: x\n    expires: march\n")
      expect(err).to eq("reanimator: Waiver 1 has expires march, which is not a date; give one such as `expires: 2030-12-31`.\n")
      expect(status.exitstatus).to eq(1)
    end
  end

  describe "secrets and limits under security" do
    def load_security(yaml)
      described_class.load(make_repo(files: {".reanimator.yml" => "version: 1\nintent: maintain\nsecurity:\n#{yaml.gsub(/^/, "  ")}"}))
    end

    def rejects(yaml, message)
      expect { load_security(yaml) }.to raise_error(Reanimator::ContractError, message)
    end

    it "reads paths to hide, environment names to drop and limits" do
      file = load_security("secrets:\n  paths: [\"~/.aws\", /etc/creds]\n  env: [AWS_PROFILE]\nlimits:\n  memory_mb: 2048\n")

      expect(file.security[:secrets]).to eq(paths: ["~/.aws", "/etc/creds"], env: ["AWS_PROFILE"])
      expect(file.security[:limits]).to eq(memory_mb: 2048)
    end

    it "refuses secrets of the wrong shape, naming what was expected" do
      rejects("secrets: ~/.aws", /\Asecurity secrets must be a mapping such as `secrets: \{paths: \[~\/.aws\], env: \[AWS_PROFILE\]\}`/)
      rejects("secrets:\n  unhide: [HOME]", "security secrets has unhide; it takes paths: and env:.")
      rejects("secrets:\n  paths: ~/.aws", /\Asecurity secrets paths must be a list such as `\[~\/.aws\]`/)
      rejects("secrets:\n  paths: [config/master.key]", /security secrets path "config\/master.key" is not a path it can hide; give an absolute path or one under ~\//)
      rejects("secrets:\n  paths: [/]", /security secrets path "\/" is not a path it can hide/)
      rejects("secrets:\n  env: [\"AWS KEY\"]", /security secrets env "AWS KEY" is not an environment variable name/)
    end

    it "refuses limits that are not whole positive numbers under known names" do
      rejects("limits: 4096", /\Asecurity limits must be a mapping such as `limits: \{memory_mb: 2048\}`, got 4096\./)
      rejects("limits:\n  memory: 4GiB", "security limits has memory; known limits are cpu_seconds, memory_mb, processes, open_files.")
      rejects("limits:\n  memory_mb: 0", "security limits memory_mb is 0; give a whole number above zero, such as `memory_mb: 4096`.")
      rejects("limits:\n  processes: lots", /security limits processes is "lots"/)
    end

    it "round-trips declared secrets and limits through an export" do
      root = make_repo(files: {".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\nsecurity:\n  posture: balanced\n" \
        "  secrets:\n    paths: [\"~/.aws\"]\n  limits:\n    processes: 256\n"})
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
      exported = described_class.new(YAML.safe_load(described_class.dump(contract.to_contract_hash)))

      expect(exported.security).to eq(posture: "balanced", secrets: {paths: ["~/.aws"]}, limits: {processes: 256})
    end
  end
end
