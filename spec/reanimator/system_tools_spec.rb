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

  # A confined check's user namespace maps only the invoking user, so the
  # host's root is shown as the overflow number there, and nowhere else.
  describe "the owner it takes for the system" do
    def unmapped(map, overflow: "65534\n")
      dir = make_repo(files: {"map" => map, "overflow" => overflow})
      described_class.unmapped_uid(map: File.join(dir, "map"), overflow: File.join(dir, "overflow"))
    end

    it "is an unmapped user only where root is not mapped" do
      expect(unmapped("      1000       1000          1\n")).to eq(65_534)
      expect(unmapped("         0          0 4294967295\n")).to be_nil
      expect(unmapped("         0       1000          1\n")).to be_nil
      expect(unmapped("1000 1000 1\n0 100000 65536\n")).to be_nil
    end

    it "is never a number the namespace maps, nor one it cannot read" do
      expect(unmapped("     65534       1000          1\n")).to be_nil
      expect(unmapped("1000 1000 1\n", overflow: "")).to be_nil
      expect(unmapped("")).to be_nil
      expect(described_class.unmapped_uid(map: "/no/such/map")).to be_nil
    end

    it "is never the invoking user, unless that is root" do
      skip "running as root" if Process.uid.zero?
      expect(described_class.system_owner?(Process.uid)).to be(false)
    end
  end

  def with_path(path)
    saved = ENV["PATH"]
    ENV["PATH"] = path
    yield
  ensure
    ENV["PATH"] = saved
  end
end
