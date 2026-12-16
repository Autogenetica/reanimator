# frozen_string_literal: true

RSpec.describe Reanimator::BaselineRunner do
  def baseline_for(files, execute: false)
    contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(make_repo(files: files))).resolve
    described_class.new(contract, execute: execute).run
  end

  describe "the read-only default" do
    it "plans command checks without executing them and reports Unproven" do
      baseline = baseline_for({"Gemfile" => "gemspec\n", "widget.gemspec" => "x"})

      expect(baseline.executed?).to be(false)
      expect(baseline.tally).to include(planned: a_value > 0)
      expect(baseline.state.to_sym).to eq(:unproven)
    end

    it "still runs native evaluators, so evidence is graded with no execution" do
      files = {
        "Gemfile" => "gemspec\n",
        "widget.gemspec" => "Gem::Specification.new { |s| s.required_ruby_version = '>= 3.1.0' }\n",
        "README.md" => "# widget"
      }
      baseline = baseline_for(files)
      support = baseline.results.find { |r| r.criterion.id == :support_matrix }
      # support_matrix is native: it grades declared-but-untested Ruby as
      # missing evidence even though nothing executed.
      expect(support.status).to eq(:missing_evidence)
    end
  end

  # Found running against psf/requests: the generic profile requires nothing,
  # so a repository it cannot speak for read "ALIVE — 100% (0/0 required)".
  # Having nothing to prove is not proof.
  describe "a repository nothing is required of" do
    let(:files) { {"README.md" => "# x", "LICENSE" => "MIT", "setup.py" => ""} }

    it "is Unproven, not Alive, though its README and licence are found" do
      baseline = baseline_for(files)

      expect(baseline.result_for(:documented)).to be_verified
      expect(baseline.result_for(:licensed)).to be_verified
      expect(baseline.results.none?(&:required?)).to be(true)
      expect(baseline.state.to_sym).to eq(:unproven)
    end

    it "says no rate applies, and how to give it something to prove" do
      report = Reanimator::Reports::Baseline.new(baseline_for(files)).render

      expect(report).to include("Verified Vitality Rate: n/a (no required checks)")
      expect(report).not_to include("100%")
      expect(report).to include("No required check runs the code")
        .and include("The generic profile requires no check")
        .and include("set required: true on one you already declare")
        .and include("acceptance:")
      expect(baseline_for(files).to_h[:verified_vitality_rate]).to be_nil
    end

    it "reads Unproven under incubate too, the intent such repositories are given" do
      incubating = files.merge(".reanimator.yml" => "version: 1\nintent: incubate\nprofile: generic\n")

      expect(baseline_for(incubating).state.to_sym).to eq(:unproven)
    end

    it "explains itself on the check surface, in repair, and in a portfolio" do
      root = make_repo(files: files.merge(".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\n"))
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
      gap = "No required check runs the code"

      [false, true].each do |execute|
        check = Reanimator::Reports::GitHubCheck.new(described_class.new(contract, execute: execute).run).render
        expect(check).to include("Not proven: #{gap}")
        expect(check).not_to include("run with execution to confirm")
        expect(check).not_to include("No maintenance change")
      end

      run = Reanimator::RepairRun.new(contract).run
      expect(run.reason).to include("nothing is proven either").and include(gap)

      portfolio = Reanimator::Reports::PortfolioBaseline.new([described_class.new(contract).run]).render
      expect(portfolio).to include(gap)
    end

    # Round 2 of review on #27: rails-legacy's required checks are a README
    # and git history, so under maintain it read ALIVE with nothing executed.
    it "is not earned by inspections, from a built-in profile or declared" do
      legacy = make_repo(files: {
        "README.md" => "# app",
        ".reanimator.yml" => "version: 1\nintent: maintain\nprofile: rails-legacy\n"
      }, git: true)
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(legacy)).resolve
      expect(described_class.new(contract).run.state.to_sym).to eq(:unproven)

      declared = files.merge("SECURITY.md" => "Mail us.", ".reanimator.yml" => <<~YAML)
        version: 1
        intent: maintain
        profile: generic
        acceptance:
          checks:
            - id: readme
              evaluator: documentation_check
              target: README
              required: true
            - id: policy
              evaluator: security_evidence
              target: security_policy
              required: true
      YAML
      baseline = baseline_for(declared)
      expect(baseline.result_for(:readme)).to be_verified
      expect(baseline.state.to_sym).to eq(:unproven)
    end

    # Round 3 of review on #27: nothing pinned "required", so an optional
    # command passing beside a required inspection could have earned Alive.
    it "is not earned by an optional command, however well it passes" do
      optional = files.merge(".reanimator.yml" => <<~YAML)
        version: 1
        intent: maintain
        profile: generic
        acceptance:
          checks:
            - id: docs
              evaluator: documentation_check
              target: README
              required: true
            - id: tests
              run: "true"
              required: false
      YAML
      baseline = baseline_for(optional, execute: true)

      expect(baseline.result_for(:tests)).to be_verified
      expect(baseline.state.to_sym).to eq(:unproven)
    end

    it "tells a contract that runs nothing so, even while other findings are open (rails-legacy, shallow)" do
      legacy = {"README.md" => "# app", ".reanimator.yml" => "version: 1\nintent: maintain\nprofile: rails-legacy\n"}
      _full, shallow = make_shallow_clone(files: legacy, commits: 3)
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(shallow)).resolve
      baseline = described_class.new(contract).run

      expect(baseline.result_for(:"source-readable").status).to eq(:missing_evidence)
      expect(Reanimator::Reports::Baseline.new(baseline).render)
        .to include("No required check runs the code")
        .and include("The rails-legacy profile requires no check that runs the code")
    end

    # Round 7 of review on #27: the note was keyed on proof_gap, and keying it
    # on "no check runs the code" passed every spec while dropping it here.
    it "marks a full rate as none running the code when the only check that would is waived" do
      waived = files.merge(".reanimator.yml" => <<~YAML)
        version: 1
        intent: maintain
        profile: generic
        acceptance:
          checks:
            - id: tests
              run: "false"
            - id: docs
              evaluator: documentation_check
              target: README
        waivers:
          - target: tests
            reason: "suite broken; TICKET-1"
            expires: 2999-01-01
      YAML
      report = Reanimator::Reports::Baseline.new(baseline_for(waived, execute: true)).render

      expect(report).to include("Verified Vitality Rate: 100% (1/1 required; none runs the code, 1 accepted risk)")
    end

    it "does not say nothing runs the code where checks that run it were only planned" do
      gem = baseline_for({"Gemfile" => "gemspec\n", "widget.gemspec" => "x"})
      report = Reanimator::Reports::Baseline.new(gem).render

      expect(gem.state.to_sym).to eq(:unproven)
      expect(gem.proof_gap).to be_nil
      expect(report).not_to include("none runs the code")
      expect(report).not_to include("No required check runs the code")
    end

    it "is earned by a declared command that runs and passes, and then explains nothing" do
      ran = files.merge(".reanimator.yml" => <<~YAML)
        version: 1
        intent: incubate
        profile: generic
        acceptance:
          checks:
            - id: works
              run: "true"
              required: true
      YAML
      alive = baseline_for(ran, execute: true)
      expect(alive.state.to_sym).to eq(:alive)
      expect(alive.proof_gap).to be_nil
      report = Reanimator::Reports::Baseline.new(alive).render
      expect(report).not_to include("runs the code")
      expect(report).not_to include("waived")
      expect(Reanimator::Reports::GitHubCheck.new(alive).render).not_to include("Not proven")
    end

    it "tells an incubating contract with only an optional command that nothing required runs the code" do
      optional = files.merge(".reanimator.yml" => <<~YAML)
        version: 1
        intent: incubate
        profile: generic
        acceptance:
          checks:
            - id: tests
              run: "true"
              required: false
      YAML
      baseline = baseline_for(optional, execute: true)

      expect(baseline.state.to_sym).to eq(:unproven)
      expect(baseline.proof_gap).to start_with("No required check runs the code")
      expect(Reanimator::Reports::Baseline.new(baseline).render).to include("requires no check that runs the code")
    end

    it "keeps an intent that never reads Alive where it was" do
      files_preserved = files.merge(".reanimator.yml" => "version: 1\nintent: monitor\nprofile: generic\n")

      sleeping = baseline_for(files_preserved)
      expect(sleeping.state.to_sym).to eq(:sleeping)
      expect(sleeping.proof_gap).to be_nil
      expect(Reanimator::Reports::Baseline.new(sleeping).render).not_to include("runs the code")
    end
  end

  describe "a preserved artifact" do
    it "is Sleeping once integrity and documentation are proven, without executing anything" do
      root = make_repo(files: {
        "README.md" => "# reproduce me",
        ".reanimator.yml" => "version: 1\nintent: preserve\nprofile: rails-legacy\n"
      }, git: true)
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
      baseline = described_class.new(contract).run

      expect(baseline.executed?).to be(false)
      expect(baseline.state.to_sym).to eq(:sleeping)
      expect(baseline.verified_vitality_rate).to eq(1.0)
    end
  end

  describe "a preserved artifact with no commits yet" do
    it "does not attest a history that does not exist" do
      root = make_repo(files: {
        "README.md" => "# reproduce me",
        ".reanimator.yml" => "version: 1\nintent: preserve\nprofile: rails-legacy\n"
      })
      system("git", "-C", root, "init", "-q", out: File::NULL, err: File::NULL)
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve

      readable = described_class.new(contract).run.result_for(:"source-readable")
      expect(readable.status).to eq(:missing_evidence)
      expect(readable.detail).to include("No commit could be read")
    end
  end

  describe "a preserved artifact checked out shallow" do
    it "does not attest intact history it cannot see" do
      files = {
        "README.md" => "# reproduce me",
        ".reanimator.yml" => "version: 1\nintent: preserve\nprofile: rails-legacy\n"
      }
      _full, shallow = make_shallow_clone(files: files, commits: 5)
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(shallow)).resolve
      baseline = described_class.new(contract).run

      readable = baseline.result_for(:"source-readable")
      expect(readable.status).to eq(:missing_evidence)
      expect(readable.detail).to include("shallow").and include("fetch-depth: 0")
      expect(baseline.state.to_sym).to eq(:unproven)
    end
  end

  describe "bounded execution" do
    it "verifies a passing required check and reports Alive" do
      files = {
        "README.md" => "# x",
        ".reanimator.yml" => <<~YAML
          version: 1
          intent: maintain
          profile: generic
          acceptance:
            checks:
              - id: ok
                run: "true"
                required: true
        YAML
      }
      baseline = baseline_for(files, execute: true)

      expect(baseline.executed?).to be(true)
      expect(baseline.results.find { |r| r.criterion.id == :ok }).to be_verified
      expect(baseline.state.to_sym).to eq(:alive)
    end

    it "reports At risk when a required check fails" do
      files = {
        ".reanimator.yml" => <<~YAML
          version: 1
          intent: maintain
          profile: generic
          acceptance:
            checks:
              - id: must
                run: "false"
                required: true
        YAML
      }
      baseline = baseline_for(files, execute: true)
      expect(baseline.results.find { |r| r.criterion.id == :must }).to be_failed
      expect(baseline.state.to_sym).to eq(:at_risk)
    end

    it "does not execute when the global allowance is off" do
      Reanimator.configure { |c| c.allow_execution = false }
      files = {
        ".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\n" \
          "acceptance:\n  checks:\n    - id: ok\n      run: \"true\"\n      required: true\n"
      }
      baseline = baseline_for(files, execute: true)
      expect(baseline.executed?).to be(false)
      expect(baseline.results.find { |r| r.criterion.id == :ok }.status).to eq(:planned)
    end

    it "runs commands in a disposable copy, leaving the original tree untouched" do
      path = make_repo(files: {
        ".reanimator.yml" => <<~YAML
          version: 1
          intent: maintain
          profile: generic
          acceptance:
            checks:
              - id: writes
                run: "touch sentinel.txt"
                required: true
        YAML
      })
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(path)).resolve
      baseline = described_class.new(contract, execute: true).run

      # The command ran (exit 0), but its side effect landed in the throwaway
      # copy - the real working tree never sees sentinel.txt.
      expect(baseline.results.find { |r| r.criterion.id == :writes }).to be_verified
      expect(File.exist?(File.join(path, "sentinel.txt"))).to be(false)
    end
  end
end
