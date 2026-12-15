# frozen_string_literal: true

# Section 12 makes the security posture a first-class, named decision. These
# examples pin the behavior that makes it more than a label: the posture, not
# the project's shape, decides how much security evidence a repository has to
# show, and a repository with none of it can no longer read as fully alive
# under a posture that asks for it.
RSpec.describe "security posture enforcement" do
  def baseline_for(files, execute: false)
    repository = Reanimator::Repository.at(make_repo(files: files))
    contract = Reanimator::EffectivePolicyResolver.new(repository).resolve
    Reanimator::BaselineRunner.new(contract, execute: execute).run
  end

  def declaring(posture, extra = "")
    <<~YAML
      version: 1
      intent: maintain
      profile: generic
      security:
        posture: #{posture}
      #{extra}
    YAML
  end

  it "stops a repository with no security evidence from reading as fully alive under strict" do
    baseline = baseline_for({"README.md" => "# widget", ".reanimator.yml" => declaring(:strict)})

    expect(baseline.state.to_sym).to eq(:unproven)
    expect(baseline.verified_vitality_rate).to eq(0.0)
    expect(baseline.unresolved_required.map { |r| r.criterion.id })
      .to contain_exactly(:"security-policy", :"security-dependency-review", :"security-secret-scanning")
  end

  it "reports the same gaps under balanced without blocking, because the posture is the knob" do
    # One required check that runs and passes, so Alive is earned and only
    # the posture's demands could stand in its way: a contract that runs
    # nothing reads Unproven whatever the posture (ADR-013).
    code_check = <<~YAML
      acceptance:
        checks:
          - id: works
            run: "true"
            required: true
    YAML
    baseline = baseline_for({"README.md" => "# widget", ".reanimator.yml" => declaring(:balanced, code_check)}, execute: true)

    expect(baseline.state.to_sym).to eq(:alive)
    expect(baseline.unresolved_required).to be_empty
    expect(baseline.result_for(:"security-secret-scanning").status).to eq(:missing_evidence)
    expect(baseline.result_for(:"security-secret-scanning").detail).to include("gitleaks")
  end

  it "credits evidence the repository already has rather than asking for it again" do
    baseline = baseline_for({
      "SECURITY.md" => "Mail security@example.com.",
      ".github/workflows/ci.yml" => "jobs:\n  scan:\n    steps:\n      - uses: gitleaks/gitleaks-action@v2\n",
      ".reanimator.yml" => declaring(:strict)
    })

    expect(baseline.result_for(:"security-policy")).to be_verified
    expect(baseline.result_for(:"security-secret-scanning")).to be_verified
    expect(baseline.unresolved_required.map { |r| r.criterion.id }).to eq([:"security-dependency-review"])
  end

  it "lets an owner accept a missing control as attributable risk instead of faking the evidence" do
    baseline = baseline_for({".reanimator.yml" => declaring(:local, <<~YAML)})
      waivers:
        - target: security-secret-scanning
          reason: "no third-party scanners on this air-gapped runner; TICKET-7"
          expires: 2999-01-01
    YAML

    secrets = baseline.result_for(:"security-secret-scanning")
    expect(secrets).to be_accepted_risk
    expect(secrets.detail).to include("TICKET-7")
    # Accepted, so it neither blocks nor counts as failed; nothing runs the
    # code here, so the run is Unproven rather than Alive (ADR-013).
    expect(baseline.unresolved_required).to be_empty
    expect(baseline.state.to_sym).to eq(:unproven)
  end

  # Review of #27: under strict, three files earned "ALIVE 100% (3/3)" with
  # nothing executed - Alive from documents about controls, not the code.
  it "never reads Alive on security evidence alone" do
    baseline = baseline_for({
      "SECURITY.md" => "Mail security@example.com.",
      ".github/dependabot.yml" => "version: 2\n",
      ".github/workflows/ci.yml" => "jobs:\n  scan:\n    steps:\n      - uses: gitleaks/gitleaks-action@v2\n",
      ".reanimator.yml" => declaring(:strict)
    })

    expect(baseline.unresolved_required).to be_empty
    expect(baseline.verified_vitality_rate).to eq(1.0)
    expect(baseline.state.to_sym).to eq(:unproven)
    expect(baseline.proof_gap).to include("No required check runs the code")
    expect(Reanimator::Reports::Baseline.new(baseline).render)
      .to include("Verified Vitality Rate: 100% (3/3 required; none runs the code)")
  end

  it "treats a contract naming an unknown control as an error, and an error as unproven" do
    baseline = baseline_for({".reanimator.yml" => <<~YAML})
      version: 1
      intent: maintain
      profile: generic
      acceptance:
        checks:
          - id: vibes
            claim: "vibes are immaculate"
            evaluator: security_evidence
            target: vibes
            required: true
    YAML

    vibes = baseline.result_for(:vibes)
    expect(vibes.status).to eq(:error)
    expect(vibes.detail).to include("Unknown security control")
    # "We could not tell" is not proof: a broken check must never read green.
    expect(baseline.state.to_sym).to eq(:unproven)
  end
end
