# frozen_string_literal: true

# ADR-010 decision 6: Apple container confinement picks the pinned image by
# the contract's Ruby floor; a floor that cannot be read chooses nothing.
RSpec.describe Reanimator::RubyFloor do
  def floor(files) = described_class.of(Reanimator::Discovery.new(make_repository(files: files)).run)

  it "is the lowest version any declared requirement admits, as major.minor" do
    expect(floor("x.gemspec" => %(Gem::Specification.new { |s| s.required_ruby_version = ">= 3.3.0" }),
      ".ruby-version" => "4.0.7\n")).to eq("3.3")
  end

  it "has a minor where only a major is declared" do
    expect(floor("x.gemspec" => %(Gem::Specification.new { |s| s.required_ruby_version = ">= 4" }))).to eq("4.0")
  end

  it "is that of Reanimator's own fixture, so an agent can be commissioned on a Mac" do
    path = Reanimator::Commissioning::Fixture.build
    expect(Reanimator::Confinement::AppleContainer::IMAGES).to include(described_class.of(Reanimator::Discovery.new(Reanimator::Repository.at(path)).run))
  ensure
    FileUtils.remove_entry(path) if path
  end

  it "is none when nothing is declared, or a requirement cannot be read" do
    expect(floor("Gemfile" => "")).to be_nil
    expect(floor("Gemfile" => %(ruby "not a version"\n))).to be_nil
    expect(floor("Gemfile" => %(ruby ">= 3.3"\n), "x.gemspec" => %(require_relative "missing"\nGem::Specification.new { |s| s.name = "x" }))).to be_nil
  end
end
