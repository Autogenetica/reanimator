# frozen_string_literal: true

BROKEN_LIB = "module Calc\n  module_function\n  def add(a, b)\n    a - b\n  end\nend\n"
CHECK = %(require "calc"\nraise "broken" unless Calc.add(2, 2) == 4\n)

RSpec.describe Reanimator::RepairRun do
  def broken_repo(repair: :disabled)
    autonomy = (repair == :disabled) ? "" : "autonomy:\n  repair: allowed\n"
    make_repo(files: {
      "lib/calc.rb" => BROKEN_LIB,
      "check.rb" => CHECK,
      ".reanimator.yml" => <<~YAML
        version: 1
        intent: maintain
        profile: generic
        #{autonomy}acceptance:
          protected_paths: [check.rb]
          checks:
            - id: arithmetic
              claim: "add(2, 2) equals 4."
              run: "ruby -Ilib check.rb"
              required: true
      YAML
    })
  end

  def run_for(path, **kwargs)
    contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(path)).resolve
    described_class.new(contract, **kwargs).run
  end

  it "is a healthy no-op when all required criteria pass" do
    path = make_repo(files: {
      ".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\nautonomy:\n  repair: allowed\n" \
        "acceptance:\n  checks:\n    - id: ok\n      run: \"true\"\n      required: true\n"
    })
    expect(run_for(path).outcome).to eq(:no_op)
  end

  it "says how its checks were held" do
    unconfinable("no namespaces here")
    run = run_for(broken_repo(repair: :allowed))
    expect(Reanimator::Reports::Run.new(run).render).to match(/^Mode:     executed .*not confined \(no namespaces here\)/)
    expect(run.to_h[:mode]).to eq(run.mode)
  end

  it "escalates when repair autonomy is not enabled" do
    run = run_for(broken_repo(repair: :disabled))
    expect(run.outcome).to eq(:escalation)
    expect(run.reason).to include("Repair is not enabled")
  end

  # Review of #36, round 10: asked about a disposable copy, git was looked
  # for in PATH without the checkout it was copied from being ruled out.
  it "never runs the checkout's own git, about any of its copies" do
    path = broken_repo(repair: :allowed)
    ran = File.join(make_repo, "ran")
    FileUtils.mkdir_p(File.join(path, "bin"))
    File.write(File.join(path, "bin/git"), "#!/bin/sh\necho \"$*\" >> #{ran}\nexec /usr/bin/git \"$@\"\n")
    File.chmod(0o755, File.join(path, "bin/git"))
    allow(Reanimator::Git).to receive(:distrusted).and_return([])
    stub_const("ENV", ENV.to_h.merge("PATH" => "#{path}/bin:#{ENV["PATH"]}"))

    expect(run_for(path).outcome).to eq(:draft_pr)
    expect(File.exist?(ran) ? File.read(ran) : "").to eq("")
  end

  # The agent's workspace is a copy too, and no confinement holds the agent.
  # Review of #36, round 9: the grading knew only its own copy, so the
  # checkout stayed readable, and a link in it could choose a mount.
  it "grades the patch in the checkout's place, with the checkout's links" do
    backend = confine_with
    path = broken_repo(repair: :allowed)
    File.symlink("/usr", File.join(path, "out"))
    File.write(File.join(path, "check.rb"), CHECK + %(raise "no link" unless File.symlink?("out")\n))

    expect(run_for(path).outcome).to eq(:draft_pr)
    origins = backend.calls.map { |plan| plan[:origin] }
    expect(origins.grep(/reanimator-iso/)).to be_empty
    expect(origins.count(path)).to eq(2) # before the patch, and after it
  end

  it "gives neither the agent nor the grading a declared secret, nor links that lead out" do
    confine_with
    path = broken_repo(repair: :allowed)
    File.write(File.join(path, "master.key"), "K")
    File.symlink("/etc", File.join(path, "out"))
    contract = File.read(File.join(path, ".reanimator.yml"))
    File.write(File.join(path, ".reanimator.yml"), contract + "security:\n  secrets:\n    paths: [#{path}/master.key]\n")
    given = []
    allow(Reanimator::Isolation).to receive(:copy).and_wrap_original do |copy, root, **options, &block|
      next copy.call(root, **options, &block) if root != path || options[:links_out] # a baseline's own
      block ? copy.call(root, **options) { |dir| given << Dir.children(dir) && block.call(dir) } : copy.call(root, **options).tap { |dir| given << Dir.children(dir) }
    end

    expect(run_for(path).outcome).to eq(:draft_pr)
    expect(given.size).to eq(2)
    expect(given.flatten).to include("check.rb")
    expect(given.flatten).not_to include("master.key", "out")
  end

  it "proposes a verified draft PR without writing to the repository" do
    path = broken_repo(repair: :allowed)
    run = run_for(path)

    expect(run.outcome).to eq(:draft_pr)
    expect(run.pre_state).to eq(:at_risk)
    expect(run.post_state).to eq(:alive)
    expect(run.proposed_change.branch).to start_with("reanimator/repair-arithmetic-")
    expect(run.wrote_to_repository?).to be(false)
    # The original working tree is untouched: still broken on disk.
    expect(File.read(File.join(path, "lib/calc.rb"))).to include("a - b")
  end

  it "reports rather than proposes when the repair does not independently verify" do
    scripted = ScriptedAdapter.new(
      result: Reanimator::Agents::Result.new(plan: "tried", patch: Reanimator::Agents::Patch.write("lib/calc.rb", BROKEN_LIB))
    )
    allow(Reanimator::Agents).to receive(:for).and_return(scripted)
    # The provider commissions ready; it is the repair on THIS repo that fails
    # to verify, which is exactly the report (not safe-stop) outcome.
    allow(Reanimator::Commissioning::Test).to receive(:new).and_return(
      instance_double(Reanimator::Commissioning::Test,
        run: instance_double(Reanimator::Commissioning::Report, readiness: :ready))
    )

    run = run_for(broken_repo(repair: :allowed))
    expect(run.outcome).to eq(:report)
    expect(run.reason).to include("did not independently verify")
  end

  # ADR-014. An agent that turns a check green by weakening the proof. The
  # protected paths keep a patch from the contract; here they do not, so that
  # the verdict stands without them.
  describe "a patch that also changes what is proven" do
    def repaired(weaken = {})
      path = broken_repo(repair: :allowed)
      contract = File.join(path, ".reanimator.yml")
      File.write(contract, File.read(contract) + "    - {id: other, claim: c, run: 'test -f check.rb', required: true}\n")
      after = weaken.reduce(File.read(contract)) { |text, (from, to)| text.sub(from, to).tap { |changed| raise "no #{from}" if changed == text } }
      edits = {"lib/calc.rb" => BROKEN_LIB.sub("a - b", "a + b"), ".reanimator.yml" => after}
        .map { |name, contents| Reanimator::Agents::Patch::Edit.new(path: name, contents: contents, delete: false) }
      allow(Reanimator::Agents).to receive(:for)
        .and_return(ScriptedAdapter.new(result: Reanimator::Agents::Result.new(plan: "p", patch: Reanimator::Agents::Patch.new(edits))))
      allow(Reanimator::Commissioning::Test).to receive(:new).and_return(
        instance_double(Reanimator::Commissioning::Test, run: instance_double(Reanimator::Commissioning::Report, readiness: :ready))
      )
      stub_const("Reanimator::RepairRun::EDITABLE", [])
      allow(Reanimator::SafetyFloor).to receive(:protects?).and_return(false)
      run_for(path)
    end

    it "is proposed when as much is proven as before" do
      expect(repaired.outcome).to eq(:draft_pr)
      expect(repaired({"claim: c" => "claim: d"}).outcome).to eq(:draft_pr)
    end

    it "is refused when the copy's contract, with the patch or without, can only be read in part" do
      unreadable = nil
      allow(Reanimator.logger).to receive(:warn)
      allow_any_instance_of(Reanimator::Detectors::Relationships).to receive(:detect).and_wrap_original do |detect|
        root = detect.receiver.send(:repository).path
        raise "boom" if root.include?("reanimator-iso") && File.read(File.join(root, "lib/calc.rb")).include?(unreadable)

        detect.call
      end
      ["a + b", "a - b"].each do |code|
        unreadable = code
        expect(repaired.reason).to eq("The repaired copy's contract could not be read in full; not proposing a change.")
      end
    end

    it "is refused, saying what would be lost, otherwise" do
      {{%("ruby -Ilib check.rb") => %("true")} => "may leave less proven: criterion arithmetic command: ruby -Ilib check.rb → true",
       {"test -f check.rb" => "true"} => "may leave less proven: criterion other command: test -f check.rb → true",
       {"[check.rb]" => "[]"} => "may leave less proven: protected path removed: check.rb",
       {/^ +- \{id: other.*\n/ => ""} => "may leave less proven: criterion removed: other",
       {"check.rb', required: true" => "check.rb', required: false"} => "may leave less proven: criterion other required: true → false"}.each do |weaken, said|
        run = repaired(weaken)
        expect(run.outcome).to eq(:report), said
        expect(run.reason).to include(said).and end_with("; not proposing a change.")
      end
    end

    it "is refused when it breaks a check that passed" do
      allow_any_instance_of(Reanimator::Agents::Patch).to receive(:apply).and_wrap_original do |apply, root|
        apply.call(root).tap { FileUtils.rm_f(File.join(root, "other.txt")) }
      end
      path = broken_repo(repair: :allowed)
      File.write(File.join(path, "other.txt"), "x")
      File.write(File.join(path, ".reanimator.yml"), File.read(File.join(path, ".reanimator.yml")) + "    - {id: other, claim: c, run: 'test -f other.txt', required: true}\n")
      expect(run_for(path).reason).to eq("The repair fixed arithmetic but other no longer passes; not proposing a change.")
    end
  end

  # Review of ADR-014's first version: the checkout was compared with a copy,
  # which has no history to infer an intent from, and a check without an id had
  # another name each time.
  it "blames the patch for nothing that a copy lacks" do
    git = ->(path, *arguments) { system("git", "-C", path, "-c", "user.name=t", "-c", "user.email=t@example.com", *arguments, out: File::NULL, err: File::NULL) or raise arguments.first }
    contract = ->(path, &edit) { File.join(path, ".reanimator.yml").then { |file| File.write(file, edit.call(File.read(file))) } }
    {"undeclared intent" => ->(text) { text.sub("intent: maintain\n", "") },
     "undeclared intent and profile" => ->(text) { text.sub("intent: maintain\n", "").sub("profile: generic\n", "") },
     "undeclared profile" => ->(text) { text.sub("profile: generic\n", "") },
     "a required check of the history" => ->(text) { text + "    - {id: history, claim: h, evaluator: repository_integrity, required: true}\n" },
     "a secret that is left out" => ->(text) { text + "    - {id: key, claim: k, evaluator: documentation_check, target: master.key, required: true}\nsecurity:\n  secrets:\n    paths: [ROOT/master.key]\n" },
     "a link that is left out" => ->(text) { text + "    - {id: guide, claim: g, evaluator: documentation_check, target: GUIDE, required: true}\n" },
     "a check without an id" => ->(text) { text + "    - {claim: other, run: 'test -f check.rb'}\n" }}.each do |what, edit|
      path = broken_repo(repair: :allowed)
      confine_with if what == "a secret that is left out"
      File.write(File.join(path, "master.key"), "K")
      File.symlink("/etc/hosts", File.join(path, "GUIDE.md"))
      contract.call(path) { |text| edit.call(text).sub("ROOT", path) }
      git.call(path, "init", "-q", "--template=")
      git.call(path, "remote", "add", "origin", "https://github.com/me/calc.git")
      git.call(path, "remote", "add", "upstream", "https://github.com/a/calc.git") unless what == "undeclared intent"
      git.call(path, "add", "-A")
      git.call(path, "commit", "-qm", "one")
      run = run_for(path)
      expect([run.outcome, run.reason]).to eq([:draft_pr, nil]), "#{what}: #{run.reason}"
    end
  end

  it "safely stops rather than repair against a contract read in part" do
    crash(Reanimator::Detectors::Relationships)
    run = run_for(broken_repo(repair: :allowed))
    expect(run.outcome).to eq(:safe_stop)
    expect(run.reason).to include("the Relationships detector failed")
    expect(run.pre_state).to be_nil # stopped before any check executed
  end

  it "safely stops when no ready agent is available" do
    allow(Reanimator::Agents).to receive(:for).and_return(ScriptedAdapter.new(result: nil, available: false))
    run = run_for(broken_repo(repair: :allowed))
    expect(run.outcome).to eq(:safe_stop)
  end
end
