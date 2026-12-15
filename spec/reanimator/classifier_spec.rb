# frozen_string_literal: true

RSpec.describe Reanimator::Classifier do
  def classify(**kwargs)
    described_class.new(make_repository(**kwargs)).classify
  end

  it "defaults a fork to upstream observation" do
    result = classify(files: {"README.md" => "# x"}, upstream: "https://github.com/o/p.git")
    expect(result.cohort.key).to eq(:fork_observation)
    expect(result.suggested_intent).to eq(:upstream)
  end

  it "suggests a constrained profile for hardware projects" do
    result = classify(files: {"Gemfile" => "gem 'rpi_gpio'\n"})
    expect(result.cohort.key).to eq(:constrained)
    expect(result.suggested_intent).to eq(:monitor)
  end

  it "treats a README-only repository as a concept to incubate" do
    result = classify(files: {"README.md" => "# just an idea"})
    expect(result.cohort.key).to eq(:readme_only)
  end

  it "recommends an active original for maintenance" do
    result = classify(files: {
      "Gemfile" => "gemspec\n", "widget.gemspec" => "x", "lib/widget.rb" => "module Widget; end\n"
    })
    expect(result.cohort.key).to eq(:active_original)
    expect(result.recommended_for_onboarding?).to be(true)
  end

  # Found running against rails/rails and heartcombo/devise checked out the
  # way CI checks out by default: the one fetched commit read as a young
  # repository with fewer than 15 commits, so every one of them was a
  # "recent experiment" to incubate.
  describe "a shallow clone" do
    let(:files) { {"Gemfile" => "gemspec\n", "widget.gemspec" => "x", "lib/widget.rb" => "module Widget; end\n"} }

    it "does not count its fetched commits as the repository's history" do
      _full, shallow = make_shallow_clone(files: files, commits: 20)
      repository = Reanimator::Repository.at(shallow)

      expect(repository.metadata).to be_shallow
      expect(repository.metadata.commit_count).to be_nil
    end

    it "is not taken for a recent experiment, and says the history was cut short" do
      _full, shallow = make_shallow_clone(files: files, commits: 20)
      result = described_class.new(Reanimator::Repository.at(shallow)).classify

      expect(result.cohort.key).to eq(:active_original)
      expect(result.confidence.to_sym).to eq(:medium)
      expect(result.reason).to include("shallow")
    end

    it "reads one holding enough commits as no experiment, with full confidence" do
      _full, shallow = make_shallow_clone(files: files, commits: 30, depth: 20)
      result = described_class.new(Reanimator::Repository.at(shallow)).classify

      expect(Reanimator::Repository.at(shallow).metadata).to be_shallow
      expect(result.cohort.key).to eq(:active_original)
      expect(result.confidence.to_sym).to eq(:high)

      # Exactly as many as an experiment may not have is already enough.
      _full, at_bound = make_shallow_clone(files: files, commits: 20, depth: 15)
      expect(described_class.new(Reanimator::Repository.at(at_bound)).classify.confidence.to_sym).to eq(:high)
      _full, below = make_shallow_clone(files: files, commits: 20, depth: 14)
      expect(described_class.new(Reanimator::Repository.at(below)).classify.confidence.to_sym).to eq(:medium)
    end

    it "still reads a stale repository as stale, since its last commit is fetched" do
      _full, shallow = make_shallow_clone(files: files, commits: 20, date: "2023-01-01T00:00:00Z")

      expect(described_class.new(Reanimator::Repository.at(shallow)).classify.cohort.key).to eq(:old_unarchived)
    end

    it "leaves a full clone classified by its real history" do
      full, _shallow = make_shallow_clone(files: files, commits: 20)
      expect(described_class.new(Reanimator::Repository.at(full)).classify.cohort.key).to eq(:active_original)

      young, _ = make_shallow_clone(files: files, commits: 3)
      expect(described_class.new(Reanimator::Repository.at(young)).classify.cohort.key).to eq(:recent_experiment)
    end
  end

  it "flags an old unarchived repository as ambiguous rather than maintained" do
    repo = make_repository(files: {"lib/old.rb" => "x\n"}, git: true)
    allow(repo.metadata).to receive(:days_since_activity).and_return(900)
    result = described_class.new(repo).classify
    expect(result.cohort.key).to eq(:old_unarchived)
  end
end
