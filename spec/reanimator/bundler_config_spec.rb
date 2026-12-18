# frozen_string_literal: true

# A Bundler config file holds settings a check needs (where the bundle is,
# which groups load) beside source credentials it must never see
# (`bundle config set github.com user:token` stores BUNDLE_GITHUB__COM).
RSpec.describe Reanimator::BundlerConfig do
  let(:written) do
    <<~YAML
      ---
      BUNDLE_PATH: "/bundle"
      BUNDLE_WITHOUT: "development:docs"
      BUNDLE_GITHUB__COM: "x:APPTOKEN"
      BUNDLE_HTTPS://RUBYGEMS__PKG__GITHUB__COM/ORG/: "x:PKGTOKEN"
      BUNDLE_MIRROR__HTTPS://RUBYGEMS__ORG/: "https://mirror.example/MIRRORTOKEN/"
      BUNDLE_SSL_CLIENT_CERT: "/home/u/client.pem"
      BUNDLE_FROZEN: "true"
    YAML
  end

  it "keeps the settings that choose where gems are and which load, and drops everything else" do
    filtered = described_class.filter(written)

    expect(filtered.text).to eq(%(---\nBUNDLE_PATH: "/bundle"\nBUNDLE_WITHOUT: "development:docs"\nBUNDLE_FROZEN: "true"\n))
    expect(filtered.dropped).to eq(4)
  end

  it "keeps no setting it does not know, so a credential under a new name is dropped too" do
    expect(described_class.filter(%(BUNDLE_SOMETHING_NEW: "secret"\nBUNDLE_PATH: "vendor"\n)).text)
      .to eq(%(BUNDLE_PATH: "vendor"\n))
  end

  it "drops a line that is not one setting per line, rather than guess what it continues" do
    filtered = described_class.filter(%(BUNDLE_PATH: "vendor"\n  - x:TOKEN\nBUNDLE_GITHUB__COM:\n  x:TOKEN\n))

    expect(filtered.text).to eq(%(BUNDLE_PATH: "vendor"\n))
    expect(filtered.dropped).to eq(3)
  end

  it "reads a file that is not UTF-8 without raising" do
    expect(described_class.filter("BUNDLE_PATH: \"/b\xFFndle\"\nBUNDLE_X__COM: \"t\"\n".b).text).to start_with("BUNDLE_PATH:")
  end
end
