# frozen_string_literal: true

# Section 12 and ADR-010 in a baseline: what holds an executed check in is
# stated on the Mode line, refused where the posture requires it and it cannot
# be had, and a check that met a limit or could not be confined is an error -
# "we could not tell" - never a failure of the code and never a pass.
RSpec.describe Reanimator::ExecutionBoundary do
  def contract_for(posture_name, run:, security: "")
    root = make_repo(files: {".reanimator.yml" => <<~YAML})
      version: 1
      intent: maintain
      profile: generic
      security:
        posture: #{posture_name}
        #{security.gsub("\n", "\n  ")}
      acceptance:
        checks:
          - id: suite
            claim: "The suite passes."
            run: #{run.inspect}
            required: true
    YAML
    Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
  end

  def baseline(posture_name, run:, security: "")
    Reanimator::BaselineRunner.new(contract_for(posture_name, run: run, security: security), execute: true).run
  end

  def mode(baseline) = Reanimator::Reports::Baseline.new(baseline).render[/^Mode: .*$/]

  def not_include(text) = satisfy { |actual| !actual.to_s.include?(text) }

  def network_namespace(prefix = %w[env REANIMATOR_EGRESS=denied])
    allow(Reanimator::EgressControl).to receive(:namespace_prefix).and_return(prefix)
  end

  it "says where a tool that a confined check lacks may be, and nothing of an unconfined one" do
    confine_with
    lacking = -> { baseline(:balanced, run: "exit 127").result_for(:suite).detail }
    expect(lacking.call).to end_with("does not see tools in your home directory")
    expect(baseline(:balanced, run: "exit 1").result_for(:suite).detail).to eq("Nonzero exit: exit 1")
    unconfinable
    Reanimator.configuration.allow_unconfined = true
    expect(lacking.call).to eq("Nonzero exit: exit 127")
  end

  # Review of 0.4.0, round 3: every job of a CI matrix over gemfiles tested the
  # default one, and passed.
  it "warns, once, that a Gemfile chosen by BUNDLE_GEMFILE is not the one checks use" do
    confine_with
    allow(Reanimator.logger).to receive(:warn)
    warned = ->(named, root = make_repo(files: {"Gemfile" => "", "gemfiles/x.gemfile" => ""})) {
      allow(Reanimator::CheckEnvironment).to receive(:base).and_return(ENV.to_h.merge("BUNDLE_GEMFILE" => named && File.join(root, named)))
      boundary = described_class.for(Reanimator::SecurityPosture[:balanced])
      2.times { boundary.run("true", workspace: make_repo, origin: root, timeout: 10) }
    }
    warned[nil]
    warned["Gemfile"]
    expect(Reanimator.logger).not_to have_received(:warn)
    warned["gemfiles/x.gemfile"]
    expect(Reanimator.logger).to have_received(:warn).with(a_string_including("BUNDLE_GEMFILE", "gemfiles/x.gemfile", "is not passed")).once
  end

  # Review of #36, round 5: the checks of a run share one copy, and one moved
  # a masked secret's directory for the next to read.
  it "asks which links a check can follow with the secrets it declares" do
    backend = confine_with
    secrets = Reanimator::Secrets.new(paths: ["/srv/private"])
    allow(backend).to receive(:reaches?).and_return(false)
    described_class.for(Reanimator::SecurityPosture[:balanced], secrets: secrets).links_out("/co").call("/srv/private")
    expect(backend).to have_received(:reaches?).with("/srv/private", "/co", secrets: secrets)
  end

  it "keeps a declared secret in the checkout from every check of a run" do
    confine_with
    root = make_repo(files: {"config/master.key" => "K"})
    File.write(File.join(root, ".reanimator.yml"), <<~YAML)
      version: 1
      intent: maintain
      profile: generic
      security:
        secrets:
          paths: [#{root}/config/master.key]
      acceptance:
        checks:
          - {id: move, claim: "a", run: "mkdir -p config && mv config moved && mkdir config && echo decoy > config/master.key", required: true}
          - {id: read, claim: "b", run: "grep -rqx K .", required: true}
    YAML
    contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
    result = Reanimator::BaselineRunner.new(contract, execute: true).run

    expect(result.result_for(:move)).to be_verified
    expect(result.result_for(:read).status).to eq(:failed)
  end

  it "gives a confined check the links that lead out of the checkout, and an unconfined one none" do
    check = "test -L out"
    linked = lambda do
      contract = contract_for(:balanced, run: check)
      File.symlink("/etc", File.join(contract.repository.path, "out"))
      Reanimator::BaselineRunner.new(contract, execute: true).run.result_for(:suite).status
    end
    confine_with
    expect(linked.call).to eq(:verified)
    unconfinable
    expect(linked.call).to eq(:failed)
  end

  it "tells the confinement the checkout's full path, however it was given" do
    backend = confine_with
    root = File.realpath(make_repo(files: {"a" => ""}))
    Dir.chdir(root) do
      boundary = described_class.new(egress: Reanimator::EgressControl.for(Reanimator::SecurityPosture[:balanced]),
        confinement: Reanimator::Confinement.for(Reanimator::SecurityPosture[:balanced], secrets: Reanimator::Secrets.none, net: false))
      Reanimator::Isolation.copy(".") { |copy| boundary.run("true", workspace: copy, origin: ".", timeout: 20) }
    end
    expect(backend.calls.first[:origin]).to eq(root)
  end

  describe "under strict and local" do
    it "refuses to execute when confinement cannot be proven, though egress can be denied" do
      network_namespace
      unconfinable("unprivileged user namespaces are unavailable")
      marker = File.join(make_repo, "ran")
      result = baseline(:strict, run: "touch #{marker}")

      expect(File.exist?(marker)).to be(false)
      expect(result.execution_refused?).to be(true)
      expect(result.result_for(:suite).status).to eq(:skipped)
      expect(result.result_for(:suite).detail).to eq("Not run: the strict posture requires checks confined to " \
        "their workspace and this runner cannot prove it (unprivileged user namespaces are unavailable); --allow-unconfined does not change that.")
      expect(mode(result)).to eq("Mode:    not executed — the strict posture requires checks confined to their " \
        "workspace and this runner cannot prove it (unprivileged user namespaces are unavailable); --allow-unconfined does not change that")
    end

    it "names both requirements when neither can be had" do
      network_namespace(nil)
      unconfinable

      expect(mode(baseline(:local, run: "true"))).to include("requires denied network egress")
        .and include("; and the local posture requires checks confined")
    end

    it "runs confined, with the network denied by the same prefix, when both are proven" do
      network_namespace
      backend = confine_with(->(net:, **) { ["env", "CONFINED_NET=#{net}"] })
      result = baseline(:strict, run: 'test "$CONFINED_NET" = true')

      expect(result.result_for(:suite)).to be_verified
      expect(backend.calls.first).to include(net: true)
      expect(mode(result)).to include("network egress denied").and include("confined to its workspace")
    end
  end

  it "runs nothing itself when it refuses, whoever forgot to ask" do
    unconfinable
    Reanimator.configuration.allow_unconfined = false
    boundary = described_class.for(Reanimator::SecurityPosture[:balanced])
    expect { boundary.run("true", workspace: "/tmp", origin: "/tmp", timeout: 5) }.to raise_error(Reanimator::PolicyViolation, /cannot prove/)
  end

  describe "under balanced" do
    it "runs unconfined when confinement cannot be proven, and says so plainly" do
      unconfinable("no Linux namespaces on arm64-darwin25")
      result = baseline(:balanced, run: "true")

      expect(result.result_for(:suite)).to be_verified
      expect(mode(result)).to include("not confined (no Linux namespaces on arm64-darwin25): checks ran as you, " \
        "able to read your home directory and Reanimator's own environment, write outside their copy, signal your " \
        "processes, and leave running a process that left their session or outlived a Reanimator killed outright")
    end

    it "confines where the host proves it, without denying the network" do
      backend = confine_with(%w[env CONFINED=yes])
      result = baseline(:balanced, run: 'test "$CONFINED" = yes')

      expect(result.result_for(:suite)).to be_verified
      expect(backend.calls.first).to include(net: false)
    end

    it "refuses once the contract declares secret environment names, which Reanimator's own environment would give away" do
      unconfinable
      result = baseline(:balanced, run: "true", security: "secrets:\n  env: [AWS_PROFILE]")

      expect(result.execution_refused?).to be(true)
    end

    it "refuses once the contract declares secret paths that only confinement can hide" do
      unconfinable
      result = baseline(:balanced, run: "true", security: "secrets:\n  paths: [\"~/.aws\"]")

      expect(result.execution_refused?).to be(true)
      expect(mode(result)).to include("contract's secrets (security.secrets) requires checks confined")
    end
  end

  describe "for every executed check" do
    before { unconfinable }

    it "passes only the environment allowlist, minus what the contract drops" do
      confine_with([])
      ENV["REANIMATOR_SPEC_TOKEN"] = "token"
      result = baseline(:balanced, run: 'test -z "$REANIMATOR_SPEC_TOKEN" && test -z "$LANG" && test -n "$PATH"',
        security: "secrets:\n  env: [LANG]")

      expect(result.result_for(:suite)).to be_verified
    ensure
      ENV.delete("REANIMATOR_SPEC_TOKEN")
    end

    it "applies the contract's limits to the check" do
      result = baseline(:balanced, run: 'test "$(ulimit -n)" = 200', security: "limits:\n  open_files: 200")

      expect(result.result_for(:suite)).to be_verified
    end

    it "reads a check that met a limit as an error naming the limit and its key, not a failure" do
      result = baseline(:balanced, run: "echo 'bash: fork: retry: Resource temporarily unavailable'; exit 1")

      suite = result.result_for(:suite)
      expect(suite.status).to eq(:error)
      expect(suite.detail).to include("process count limit (512 processes per check)").and include("security.limits.processes")
      expect(result.state.to_sym).not_to eq(:alive)
    end

    it "still fails a check whose failure is the code's own" do
      expect(baseline(:balanced, run: "exit 1").result_for(:suite).status).to eq(:failed)
    end
  end

  describe "a confined check whose confinement could not be set up" do
    it "is an error, since the check never started" do
      confine_with(->(nonce:, **) { ["sh", "-c", "echo 'reanimator-confinement[#{nonce}]: could not mask /tmp' >&2; exit 125"] },
        starts: false)
      suite = baseline(:balanced, run: "true").result_for(:suite)

      expect(suite.status).to eq(:error)
      expect(suite.detail).to eq("The check never started: its confinement could not be set up (could not mask /tmp), " \
        "so nothing is known about the code.")
    end

    # Review of #33, round 2: a check could print the setup's own words and
    # exit 125 to read as "never started", and its escape sequences reached
    # the report. Whether it started is now decided by a line carrying a
    # per-run nonce the check never sees, printed before it runs.
    it "cannot be forged by a check that started" do
      confine_with
      suite = baseline(:balanced, run: %q(printf "reanimator-confinement: \033]0;TITLE\007 forged\nunshare: forged\n"; exit 125)).result_for(:suite)

      expect(suite.status).to eq(:failed)
      expect(suite.evidence).to not_include("\e").and not_include("\a")
      expect(suite.evidence).not_to include("reanimator-confinement[")
    end
  end

  # ADR-010 decision 2: a backend that denies the network itself (Apple
  # `container --network none`) is the denial where the host has no network
  # namespace, and a check the backend cannot hold is not run without it
  # where confinement is required.
  describe "a backend that holds the network and cannot hold every check" do
    def holding(prefix: [], **options)
      backend = ConfinementStub::HoldingBackend.new(prefix, **options)
      allow(Reanimator::Confinement).to receive(:proof).and_return(Reanimator::Confinement::Proof.new(backend: backend))
      backend
    end

    it "takes the backend's own denial of the network where no namespace can deny it" do
      network_namespace(nil)
      backend = holding
      result = baseline(:strict, run: "true")

      expect(result.result_for(:suite)).to be_verified
      expect(backend.calls.first).to include(net: true)
      expect(mode(result)).to include("network egress denied: the stand-in VM has no network")
        .and include("limits as the stand-in holds them")
      expect(backend.torn_down).to eq(1)
    end

    it "does not run, under strict, a check the backend cannot hold, and says why" do
      network_namespace(nil)
      holding
      marker = File.join(make_repo, "ran")
      suite = baseline(:strict, run: "bundle exec touch #{marker}").result_for(:suite)

      expect(File.exist?(marker)).to be(false)
      expect(suite.status).to eq(:error)
      expect(suite.detail).to eq("Not run: the strict posture requires checks confined to their workspace, and this " \
        "one cannot be confined here: it needs gems.")
    end

    it "does not run it under balanced either, unless the user allowed that" do
      holding
      Reanimator.configuration.allow_unconfined = false
      marker = File.join(make_repo, "ran")
      suite = baseline(:balanced, run: "bundle exec touch #{marker}").result_for(:suite)

      expect(File.exist?(marker)).to be(false)
      expect(suite.status).to eq(:error)
      expect(suite.detail).to start_with("Not run: this check cannot be confined here: it needs gems. reanimator --allow-unconfined COMMAND runs it anyway: it then runs as you")
    end

    it "runs it unconfined under balanced, and the Mode line names it and what that exposes" do
      holding
      result = baseline(:balanced, run: "bundle --version >/dev/null 2>&1; true")

      expect(result.result_for(:suite)).to be_verified
      expect(mode(result)).to include("bundle --version >/dev/null 2>&1; true could not be confined here, or " \
        "failed so, and ran unconfined, outside all confinement: checks ran as you")
    end

    it "refuses it even under balanced once the contract declares secrets" do
      holding
      suite = baseline(:balanced, run: "bundle exec true", security: "secrets:\n  env: [AWS_PROFILE]").result_for(:suite)

      expect(suite.status).to eq(:error)
      expect(suite.detail).to include("the contract's secrets (security.secrets) requires checks confined")
    end

    it "makes an error of a check whose container could not be removed, even one that passed" do
      holding(kept: false)
      suite = baseline(:balanced, run: "true").result_for(:suite)

      expect(suite.status).to eq(:error)
      expect(suite.detail).to include("could not be removed")
    end

    it "makes an error of a confined check that failed for want of what the backend lacks" do
      holding
      Reanimator.configuration.allow_unconfined = false
      suite = baseline(:balanced, run: "echo Bundler::GemNotFound; exit 1").result_for(:suite)

      expect(suite.status).to eq(:error)
      expect(suite.detail).to start_with("it lacked its gems")
    end

    # Review of #34, round 2: `make test` needs gems as much as `rake` does,
    # and no permission of the user's could run it.
    it "runs a check once more, unconfined, that lacked its gems, if the user allowed that" do
      backend = holding(prefix: %w[env HELD=yes])
      run = 'test -z "$HELD" || { echo Bundler::GemNotFound; exit 1; }'
      result = baseline(:balanced, run: run)
      expect(result.result_for(:suite)).to be_verified
      expect(mode(result)).to include("could not be confined here, or failed so, and ran unconfined")
      expect(backend.calls.size).to eq(1)

      Reanimator.configuration.allow_unconfined = false
      suite = baseline(:balanced, run: run).result_for(:suite)
      expect(suite.status).to eq(:error)
      expect(suite.detail).to eq("it lacked its gems reanimator --allow-unconfined COMMAND runs it unconfined.")

      Reanimator.configuration.allow_unconfined = true
      network_namespace(nil)
      expect(baseline(:strict, run: run).result_for(:suite).detail).to eq("it lacked its gems")
    end

    # Review of #34, round 4: three rounds each found correct code that failed
    # only for being in the VM, by words no list had.
    it "runs any check that failed there once more, unconfined, if the user allowed that, and says where it failed if not" do
      holding(prefix: %w[env HELD=yes])
      expect(baseline(:balanced, run: 'test -z "$HELD"').result_for(:suite)).to be_verified

      Reanimator.configuration.allow_unconfined = false
      suite = baseline(:balanced, run: 'test -z "$HELD"').result_for(:suite)
      expect(suite.status).to eq(:failed)
      expect(suite.detail).to end_with("in the stand-in VM, which may be why")
    end

    # Review of #34, round 5: it ran again in the copy its failed run had
    # changed, which made a failing suite pass.
    it "runs it in a copy of its own, brought up to where the virtual machine's was" do
      backend = holding(prefix: %w[env HELD=yes])
      checks = {a: "touch built; echo ${HELD:-mac} >> who", b: "[ -e left ] || { touch left; exit 1; }", c: "[ -e built ] && [ -z \"$HELD\" ]", d: "[ -z \"$HELD\" ] && [ \"$(cat who)\" = mac ]"}
      root = make_repo(files: {".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\nacceptance:\n  checks:\n" + checks.map { |id, run| "    - {id: #{id}, claim: c, run: #{run.inspect}, required: true}\n" }.join})
      result = Reanimator.baseline(root, execute: true)

      expect(result.result_for(:b).status).to eq(:failed)
      expect(%i[a c d].map { |id| result.result_for(id).status }).to all(eq(:verified))
      expect(mode(result)).to include("except for the checks named below, confined to its workspace")
        .and include("[ -e left ] || { touch left; exit 1; }, [ -e built ]")
        .and include("before them, unconfined too, to prepare their copy: touch built; echo ${HELD:-mac} >> who)")
      expect(backend.calls.size).to eq(4)
      expect(Dir.children(root)).to eq([".reanimator.yml"])
      expect(Dir.glob(File.join(Dir.tmpdir, "reanimator-iso*")).select { |dir| File.exist?("#{dir}/built") }).to be_empty
    end

    it "lets nothing loose on the host that met a limit or its time there, or never started" do
      holding(prefix: %w[env HELD=yes])
      marker = File.join(make_repo, "ran")
      loose = %([ "$HELD" ] || touch #{marker}; )
      ["#{loose}echo 'fork: Resource temporarily unavailable'; exit 1", "#{loose}sleep 5"].each do |run|
        Reanimator::BaselineRunner.new(contract_for(:balanced, run: run), execute: true, timeout: 1).run
      end
      holding(prefix: %w[env HELD=yes], starts: false)
      expect(baseline(:balanced, run: "#{loose}exit 1").result_for(:suite).detail).to include("never started")
      backend = holding(prefix: %w[env HELD=yes])
      allow(backend).to receive(:lost).and_return("the VM was lost")
      expect(baseline(:balanced, run: "#{loose}exit 137").result_for(:suite).detail).to eq("the VM was lost")
      expect(File.exist?(marker)).to be(false)
    end

    it "runs nothing more in a copy that something may still write to, and leaves it in place" do
      allow(Reanimator.logger).to receive(:warn)
      holding(kept: false)
      boundary = described_class.for(Reanimator::SecurityPosture[:balanced])
      kept = nil
      Reanimator::Isolation.copy(make_repo(files: {"a" => "x"}), keep: -> { boundary.unsettled? }) do |workspace|
        kept = workspace
        first, second = 2.times.map { boundary.run("echo ran >> a", workspace: workspace, origin: workspace, timeout: 5) }
        expect(first.refused).to include("could not be removed")
        expect(second.refused).to include("an earlier check's virtual machine could not be removed")
        expect(second.refused).to include("container ls -a").and satisfy { |said| !said.include?("--allow-unconfined") }
        expect(File.read("#{workspace}/a").scan("ran").size).to eq(1)
      end
      expect(File.exist?("#{kept}/a")).to be(true)
      expect(Reanimator.logger).to have_received(:warn).with(/Left the disposable copy #{Regexp.escape(kept)} in place/)

      Reanimator.baseline(make_repo(files: {"b" => "", ".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\nacceptance:\n  checks:\n    - {id: t, claim: c, run: 'true', required: true}\n"}), execute: true)
      expect(Reanimator.logger).to have_received(:warn).with(/Left the disposable copy/).twice
    ensure
      FileUtils.remove_entry(kept, true) if kept
      Dir.glob(File.join(Dir.tmpdir, "reanimator-iso*")).select { |dir| File.exist?("#{dir}/b") }.each { |dir| FileUtils.remove_entry(dir, true) }
    end

    it "makes an error of a check that timed out and whose container could not be removed" do
      holding(kept: false)
      contract = contract_for(:balanced, run: "sleep 5")
      suite = Reanimator::BaselineRunner.new(contract, execute: true, timeout: 1).run.result_for(:suite)

      expect(suite.status).to eq(:error)
      expect(suite.detail).to include("could not be removed")
    end

    it "makes an error of a check that never started before its time ran out" do
      confine_with(starts: false)
      contract = contract_for(:balanced, run: "sleep 5")
      suite = Reanimator::BaselineRunner.new(contract, execute: true, timeout: 1).run.result_for(:suite)

      expect(suite.status).to eq(:error)
      expect(suite.detail).to include("never started").and include("it had not started when its time ran out")
    end

    it "does not say that checks ran where none could be held" do
      network_namespace(nil)
      holding
      expect(mode(baseline(:strict, run: "bundle exec true"))).to eq("Mode:    not executed — no check could be held: bundle exec true could not be confined here and was not run")
    end

    # Review of 0.4.0, round 4: it was what the host could do.
    it "tells a program how the checks that ran were held, not what the host could do" do
      holding
      said = lambda do |*commands, posture: :balanced, allow: true|
        Reanimator.configuration.allow_unconfined = allow
        checks = commands.each_with_index.map { |run, i| {"id" => "c#{i}", "claim" => "c", "run" => run, "required" => true} }
        root = make_repo(files: {".reanimator.yml" => YAML.dump("version" => 1, "intent" => "maintain", "profile" => "generic",
          "security" => {"posture" => posture.to_s}, "acceptance" => {"checks" => checks})})
        Reanimator.baseline(root, execute: true).to_h.values_at(:executed, :confinement)
      end
      bundled = "bundle --version >/dev/null 2>&1; true"

      expect(said["true"]).to eq([true, :confined])
      expect(said["true", bundled]).to eq([true, :partial])
      expect(said[bundled]).to eq([true, :unconfined])
      expect(said["true", bundled, allow: false]).to eq([true, :confined])
      expect(said[bundled, allow: false]).to eq([false, :none])
      expect(said[]).to eq([true, :none])
      unconfinable
      expect(said["true"]).to eq([true, :unconfined])
      expect(said["true", allow: false]).to eq([false, :refused])
      expect(Reanimator.baseline(make_repo).to_h.values_at(:executed, :confinement)).to eq([false, nil])
    end

    # Review of 0.4.0, round 5: only the run after the patch was stated.
    it "says how the checks before a patch were held, where those after it were held otherwise" do
      holding
      root = make_repo(files: {"lib/calc.rb" => "module Calc\n  module_function\n  def add(a, b)\n    a - b\n  end\nend\n",
                               "check.rb" => %(require "calc"\nraise "broken" unless Calc.add(2, 2) == 4\n),
                               ".reanimator.yml" => YAML.dump("version" => 1, "intent" => "maintain", "profile" => "generic", "autonomy" => {"repair" => "allowed"},
                                 "acceptance" => {"checks" => [{"id" => "sum", "claim" => "c", "run" => "ruby -Ilib check.rb", "required" => true}]})})
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
      run = Reanimator::RepairRun.new(contract).run
      expect([run.pre_state, run.post_state]).to eq(%i[at_risk alive])
      commissioned = Reanimator::Commissioning::Test.new(Reanimator::Agents.for(Reanimator::AgentConnection.local)).run
      expect(commissioned).to be_ready

      expect([run.mode, commissioned.mode]).to all(match(/\Abefore the patch, .*outside all confinement: .*; after it, executed .*confined to its workspace by a stand-in/))
      Reanimator.configuration.allow_unconfined = false
      expect(Reanimator::RepairRun.new(contract).run.mode).to start_with("executed (").and not_include("before the patch")
    end

    it "does not say that a contract with no command had checks held" do
      holding
      expect(mode(Reanimator.baseline(make_repo(files: {"README.md" => "x"}), execute: true))).to eq("Mode:    executed — no check has a command, so none was run")
    end

    it "claims no confinement where every check ran without it" do
      holding
      said = mode(baseline(:balanced, run: "bundle --version >/dev/null 2>&1; true"))
      expect(said).to include("no check's result is of a confined run").and include("outside all confinement")
      expect(said).not_to include("confined to its workspace by a stand-in")
    end

    it "names the check that was not run beside those that ran" do
      holding
      Reanimator.configuration.allow_unconfined = false
      boundary = described_class.for(Reanimator::SecurityPosture[:balanced])
      workspace = make_repo
      ["true", "bundle exec\ntrue"].each { |command| boundary.run(command, workspace: workspace, origin: workspace, timeout: 5) }

      expect(boundary.mode).to start_with("executed (").and end_with("; bundle exec true could not be confined here and was not run)")
    end

    it "says what could not be proven with the network denied, where it could with it open" do
      network_namespace(nil)
      backend = ConfinementStub::HoldingBackend.new([])
      allow(Reanimator::Confinement).to receive(:proof) { |net, _ruby| net ? Reanimator::Confinement::Proof.new(failure: "the network held more than loopback") : Reanimator::Confinement::Proof.new(backend: backend) }
      expect(mode(baseline(:strict, run: "true"))).to include("denied network egress").and include("the network held more than loopback")
    end
  end

  it "chooses the toolchain by the contract's Ruby floor" do
    asked = []
    allow(Reanimator::Confinement).to receive(:proof) { |net, ruby| asked << ruby and Reanimator::Confinement::Proof.new(failure: "x") }
    root = make_repo(files: {"x.gemspec" => %(Gem::Specification.new { |s| s.required_ruby_version = ">= 3.4.1" }),
                             ".ruby-version" => "4.0.7\n", ".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\n"})
    contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
    described_class.for_contract(contract)

    expect(asked).to eq(["3.4"])
  end

  it "keeps control characters a check prints, or a contract's command holds, out of the report" do
    unconfinable
    suite = baseline(:balanced, run: %q(printf "\033[2J\033]0;TITLE\007done\n"; exit 1 # ) + "\a").result_for(:suite)

    expect(suite.evidence).to eq("[2J]0;TITLEdone")
    expect(suite.detail).not_to match(/[\x00-\x08\x0b-\x1f\x7f]/)
  end

  it "plans the confinement from Reanimator's own environment, not the one the contract thins out" do
    network_namespace
    backend = confine_with
    baseline(:strict, run: "true", security: "secrets:\n  env: [HOME, GEM_HOME]")

    expect(backend.calls.first[:host]).to include("HOME" => ENV["HOME"])
  end

  # The copy took the checkout's own .bundle/config, so the checkout's is
  # one more Bundler config file the confinement must reach.
  it "tells the confinement which checkout the copy came from" do
    network_namespace
    backend = confine_with
    contract = contract_for(:strict, run: "true")
    Reanimator::BaselineRunner.new(contract, execute: true).run

    expect(backend.calls.first[:origin]).to eq(contract.repository.path)
  end

  it "never decides, so never probes, in the read-only default" do
    expect(Reanimator::Confinement).not_to receive(:proof)
    result = Reanimator::BaselineRunner.new(contract_for(:strict, run: "true")).run

    expect(result.result_for(:suite).status).to eq(:planned)
  end
end
