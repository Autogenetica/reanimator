# frozen_string_literal: true

# Review of #34: the confinement tools were found through PATH, and a
# relative entry (`bin`, `.`, Rails' `.git/safe/../../bin`) resolves against
# Reanimator's working directory - usually the repository under review - so a
# committed `bin/unshare` ran on the host before anything was proven, and
# could fake the probe.
RSpec.describe Reanimator::SystemTools do
  it "finds a tool only in a root-owned system directory, whatever PATH says" do
    repo = make_repo(files: {"bin/sh" => "#!/bin/sh\ntouch #{Dir.tmpdir}/reanimator-planted-sh\n"})
    File.chmod(0o755, File.join(repo, "bin/sh"))

    found = Dir.chdir(repo) do
      with_path("bin:.:#{repo}/bin:#{ENV["PATH"]}") { described_class.path("sh") }
    end

    expect(found).to start_with("/").and(satisfy { |path| described_class::DIRS.any? { |dir| path.start_with?("#{dir}/") || File.realpath(path).start_with?(File.realpath(dir)) } })
    expect(found).not_to start_with(File.realpath(repo))
  end

  it "trusts no directory the invoking user could write to, nor one under it" do
    mine = make_repo(files: {"tool" => ""})

    expect(described_class.trusted?(mine)).to be(false)
    expect(described_class.trusted?(File.join(mine, "tool"))).to be(false)
    expect(described_class.trusted?("/usr/bin")).to be(true)
  end

  it "has no tool that is not installed in one of those directories" do
    expect(described_class.path("reanimator-no-such-tool")).to be_nil
  end

  def with_path(path)
    saved = ENV["PATH"]
    ENV["PATH"] = path
    yield
  ensure
    ENV["PATH"] = saved
  end
end
