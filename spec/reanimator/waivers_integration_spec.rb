# frozen_string_literal: true

RSpec.describe "waivers in a baseline" do
  def baseline_for(waiver_yaml, execute: true)
    path = make_repo(files: {
      ".reanimator.yml" => <<~YAML
        version: 1
        intent: maintain
        profile: generic
        acceptance:
          checks:
            - id: must
              claim: "the invariant holds"
              run: "false"
              required: true
        #{waiver_yaml}
      YAML
    })
    contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(path)).resolve
    Reanimator::BaselineRunner.new(contract, execute: execute).run
  end

  it "records a failing required criterion as accepted risk, which is not proof the code works" do
    baseline = baseline_for(<<~YAML)
      waivers:
        - target: must
          reason: "known-flaky upstream; tracked in TICKET-42"
          expires: 2999-01-01
    YAML

    must = baseline.result_for(:must)
    expect(must).to be_accepted_risk
    expect(must.detail).to include("TICKET-42")
    # Accepted risk does not block, and is kept out of the vitality rate. But
    # with every check of the code waived nothing is verified, so the run is
    # Unproven, not Alive (ADR-013), and there is no rate to print.
    expect(baseline.unresolved_required).to be_empty
    expect(baseline.accepted_risks.map { |r| r.criterion.id }).to eq([:must])
    expect(baseline.state.to_sym).to eq(:unproven)
    expect(baseline.proof_gap).to include("waived")
    expect(baseline.verified_vitality_rate).to be_nil
    expect(baseline.to_h[:verified_vitality_rate]).to be_nil
    expect(Reanimator::Reports::Baseline.new(baseline).render)
      .to include("Verified Vitality Rate: n/a (no required check left to verify, 1 accepted risk)")
      .and include("accepted risk is not evidence")
    # It has a check of the code, so it is not told to declare one.
    expect(Reanimator::Reports::Baseline.new(baseline).render).not_to include("requires no check that runs the code")
  end

  it "still reads Alive when a waived check sits beside a verified one" do
    path = make_repo(files: {".reanimator.yml" => <<~YAML})
      version: 1
      intent: maintain
      profile: generic
      acceptance:
        checks:
          - id: must
            run: "false"
            required: true
          - id: works
            run: "true"
            required: true
      waivers:
        - target: must
          reason: "known-flaky upstream; TICKET-42"
          expires: 2999-01-01
    YAML
    contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(path)).resolve
    baseline = Reanimator::BaselineRunner.new(contract, execute: true).run

    expect(baseline.state.to_sym).to eq(:alive)
    expect(baseline.verified_vitality_rate).to eq(1.0)
  end

  it "fails closed when the waiver has expired" do
    baseline = baseline_for(<<~YAML)
      waivers:
        - target: must
          reason: "lapsed acceptance"
          expires: 2000-01-01
    YAML

    expect(baseline.result_for(:must)).to be_failed
    expect(baseline.state.to_sym).to eq(:at_risk)
    expect(baseline.accepted_risks).to be_empty
  end

  it "leaves an unwaived failure blocking" do
    baseline = baseline_for("")
    expect(baseline.result_for(:must)).to be_failed
    expect(baseline.state.to_sym).to eq(:at_risk)
  end
end
