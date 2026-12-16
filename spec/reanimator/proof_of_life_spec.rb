# frozen_string_literal: true

# ADR-013: Alive needs a verified required check that runs the code. These
# examples grade results directly, so each kind of check is judged on what it
# is rather than on whether a fixture can make it pass.
RSpec.describe Reanimator::ProofOfLife do
  def result(criterion, status)
    Reanimator::CriterionResult.new(criterion: criterion, status: status)
  end

  def profile_criterion(profile, id)
    Reanimator::Profiles.fetch(profile).resolved_criteria.find { |c| c.id == id }
  end

  def state(results, intent: :maintain) = described_class.assess(Struct.new(:intent).new(intent), results).to_sym

  # Round 4 of review on #27: a gem whose suite is waived read Alive on
  # `bundle check` and `gem build`, which run Bundler and RubyGems, not it.
  it "is not earned by resolving and packaging a gem whose tests are waived" do
    results = [
      result(profile_criterion(:"ruby-gem", :dependencies), :verified),
      result(profile_criterion(:"ruby-gem", :tests), :accepted_risk),
      result(profile_criterion(:"ruby-gem", :build), :verified)
    ]
    expect(state(results)).to eq(:unproven)

    results[1] = result(profile_criterion(:"ruby-gem", :tests), :verified)
    expect(state(results)).to eq(:alive)
  end

  it "is not earned by constrained hardware's package build alone" do
    results = [
      result(profile_criterion(:"constrained-hardware", :"unit-tests"), :accepted_risk),
      result(profile_criterion(:"constrained-hardware", :"package-build"), :verified)
    ]
    expect(state(results)).to eq(:unproven)
  end

  it "is not earned by any inspection, however it was declared" do
    %i[documentation_check repository_integrity security_evidence support_matrix].each do |evaluator|
      inspection = Reanimator::AcceptanceCriterion.new(id: :seen, claim: "x", evaluator: evaluator)
      expect(state([result(inspection, :verified)])).to eq(:unproven), evaluator.to_s
    end
  end

  it "is earned by a command the owner declares, under either intent that can be Alive" do
    declared = Reanimator::AcceptanceCriterion.new(id: :works, claim: "x", evaluator: :command, run: "true")
    expect(state([result(declared, :verified)], intent: :maintain)).to eq(:alive)
    expect(state([result(declared, :verified)], intent: :incubate)).to eq(:alive)
  end
end

RSpec.describe "a resolved contract's checks that run the code" do
  it "keeps bundle check and gem build from counting once discovered commands are substituted in" do
    root = make_repo(files: {"Gemfile" => "gemspec\n", "widget.gemspec" => "x", ".rspec" => ""})
    contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
    by_id = contract.criteria.to_h { |c| [c.id, c] }

    expect(by_id[:dependencies].run).to eq("bundle check")
    expect(by_id[:dependencies].exercises_the_code?).to be(false)
    expect(by_id[:build].exercises_the_code?).to be(false)
    expect(by_id[:tests].exercises_the_code?).to be(true)
  end

  # Round 5 of review on #27: re-pinning `build` to one gemspec dropped the
  # mark, so a waived suite read Alive again on the same two commands.
  it "keeps the mark on a check the owner re-declares under a profile command's id, inherited or not" do
    %w[ruby-gem ruby-cli].each do |profile|
      root = make_repo(files: {"Gemfile" => "gemspec\n", "widget.gemspec" => "x", ".reanimator.yml" => <<~YAML})
        version: 1
        intent: maintain
        profile: #{profile}
        acceptance:
          checks:
            - id: build
              run: "gem build widget.gemspec"
            - id: lint
              run: "bundle exec standardrb"
              required: true
            - id: smoke
              run: "ruby -e 1"
      YAML
      contract = Reanimator::EffectivePolicyResolver.new(Reanimator::Repository.at(root)).resolve
      by_id = contract.criteria.to_h { |c| [c.id, c] }

      expect(by_id[:build].owner).to eq("repository")
      expect(by_id[:build].exercises_the_code?).to be(false), profile
      expect(by_id[:lint].exercises_the_code?).to be(false), profile
      expect(by_id[:smoke].exercises_the_code?).to be(true), profile
    end
  end

  it "does not count rails-app's asset build" do
    assets = Reanimator::Profiles.fetch(:"rails-app").resolved_criteria.find { |c| c.id == :assets }
    expect(assets.exercises_the_code?).to be(false)
  end
end
