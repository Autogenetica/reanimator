# frozen_string_literal: true

# ADR-010 decision 6: Apple container confinement picks the pinned image by
# the contract's Ruby floor; a floor that cannot be read chooses nothing.
RSpec.describe Reanimator::RubyFloor do
  def floor(files) = described_class.of(Reanimator::Discovery.new(make_repository(files: files)).run)

  it "is the lowest version any declared requirement admits, as major.minor" do
    expect(floor("x.gemspec" => %(Gem::Specification.new { |s| s.required_ruby_version = ">= 3.3.0" }),
      ".ruby-version" => "4.0.7\n")).to eq("3.3")
  end

  it "is none when nothing is declared, or a requirement cannot be read" do
    expect(floor("Gemfile" => "")).to be_nil
    expect(floor("Gemfile" => %(ruby "not a version"\n))).to be_nil
  end
end
