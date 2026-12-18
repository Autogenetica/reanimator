# frozen_string_literal: true

# ADR-010 decision 3: a check is given an allowlist of the environment, so a
# token in the invoking shell never reaches repository code.
RSpec.describe Reanimator::CheckEnvironment do
  let(:source) do
    {
      "PATH" => "/usr/bin", "HOME" => "/home/u", "LANG" => "C.UTF-8", "LC_ALL" => "C.UTF-8", "CI" => "true",
      "GEM_HOME" => "/gems", "BUNDLE_PATH" => "vendor/bundle", "RUBYOPT" => "-W0",
      "REANIMATOR_GITHUB_TOKEN" => "ghp_x", "GITHUB_TOKEN" => "ghs_x", "AWS_SECRET_ACCESS_KEY" => "x",
      "BUNDLE_GITHUB__COM" => "user:token", "BUNDLE_GEMFILE" => "/original/Gemfile",
      "SSH_AUTH_SOCK" => "/tmp/agent", "HTTPS_PROXY" => "proxy.example:3128", "TMPDIR" => "/var/folders/x"
    }
  end

  it "passes what running Ruby needs and nothing else" do
    expect(described_class.for(source).keys).to contain_exactly(
      "PATH", "HOME", "LANG", "LC_ALL", "CI", "GEM_HOME", "BUNDLE_PATH", "RUBYOPT"
    )
  end

  it "drops a Bundler source's credentials and the original checkout's Gemfile" do
    expect(described_class.for(source)).not_to include("BUNDLE_GITHUB__COM", "BUNDLE_GEMFILE")
  end

  it "drops what the contract names as well, and has no way to add one back" do
    expect(described_class.for(source, drop: %w[CI GITHUB_TOKEN]).keys).not_to include("CI", "GITHUB_TOKEN")
  end

  it "starts from the environment Reanimator was given, before bundle exec added its own" do
    allow(Bundler).to receive(:original_env).and_return("PATH" => "/bin", "RUBYOPT" => "-W0")

    expect(described_class.base).to eq("PATH" => "/bin", "RUBYOPT" => "-W0")
  end
end
