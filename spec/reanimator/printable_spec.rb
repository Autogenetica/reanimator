# frozen_string_literal: true

RSpec.describe Reanimator::Printable do
  it "takes a name in whatever encoding the locale gave it, and joins the rest of a report" do
    ["caf\u00e9", "caf\u00e9".b, "caf\u00e9".dup.force_encoding(Encoding::US_ASCII)].each do |name|
      expect("Baseline \u2014 #{described_class.line(name)}").to eq("Baseline \u2014 caf\u00e9")
    end
    expect(described_class.text("caf\xE9\e[2J".b)).to eq("caf\uFFFD[2J")
    expect(described_class.text(nil)).to be_nil
  end
end
