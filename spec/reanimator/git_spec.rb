# frozen_string_literal: true

# Drift trusts this identity to decide that two snapshots describe one
# repository. The dangerous direction is collapsing two repositories into one,
# which reports "no drift" against someone else's contract. So only the known
# forges are normalised, parsed strictly the way git reads them; every other
# remote is compared exactly. Every pair that must stay distinct is pinned here,
# not just the ones that must match.
RSpec.describe Reanimator::Git do
  def identity(url) = described_class.remote_identity(url)

  describe ".remote_identity on the known forges" do
    it "names one GitHub repository the same over SSH, HTTPS, ssh:// and with a CI token" do
      ids = [
        "git@github.com:Autogenetica/reanimator.git",
        "https://github.com/Autogenetica/reanimator",
        "https://x-access-token:abc@github.com/Autogenetica/reanimator.git/", # trufflehog:ignore - fake credential fixture
        "ssh://git@github.com:22/Autogenetica/reanimator.git",
        "HTTPS://GitHub.COM/Autogenetica/Reanimator",
        " git@github.com:Autogenetica/reanimator "
      ].map { |url| identity(url) }

      expect(ids.uniq).to eq(["github.com/autogenetica/reanimator"])
    end

    it "keeps numeric owners in scp-like remotes, which never carry a port" do
      expect(identity("git@github.com:1234/widget.git")).to eq("github.com/1234/widget")
      expect(identity("git@github.com:1234/widget.git")).not_to eq(identity("git@github.com:5678/widget.git"))
    end

    it "treats GitLab and Bitbucket the same way, keeping GitLab subgroups" do
      expect(identity("git@gitlab.com:Group/Sub/Project.git")).to eq("gitlab.com/group/sub/project")
      expect(identity("https://bitbucket.org/Team/Repo")).to eq("bitbucket.org/team/repo")
    end

    it "does not take another host for a forge" do
      github = identity("git@github.com:org/repo.git")
      [
        "evil.example:x@github.com:org/repo.git",
        "evil.example:git@github.com:org/repo.git",
        "http://github.com/org/repo",
        "ssh://bob@github.com/org/repo",
        "bob@github.com:org/repo",

        "git@github.com.evil.example:org/repo.git",
        "https://github.com.evil.example/org/repo",
        "[evil.example]x@github.com:org/repo",
        "[evil.example]@github.com:org/repo",
        "ssh://[evil.example]@github.com/org/repo",
        "ssh://[evil.example:2222]@github.com/org/repo",
        'https://evil.example#@github.com/org/repo',
        "https://evil.example?@github.com/org/repo",
        "http://localhost:8000?@github.com/org/repo",
        "ssh://git@github.com:2222/org/repo",
        "https://github.com:8443/org/repo"
      ].each { |remote| expect(identity(remote)).not_to eq(github), remote }
    end

    it "compares a single-segment path or a non-ASCII spelling exactly, never as a forge" do
      ["git@github.com:repo", "git@bitbuc\u212Aet.org:org/repo"].each do |remote|
        expect(identity(remote)).to start_with("="), remote
      end
    end

    it "accepts only allow-listed characters in userinfo, so nothing can redirect the host" do
      ["[", "]", "?", "#", "\\", " ", "/", "@"].each do |char|
        expect(identity("https://evil#{char}x@github.com/org/repo")).to start_with("="), char.inspect
      end
      expect(identity("https://x-access-token:ghs_abc123@github.com/org/repo")).to eq("github.com/org/repo") # trufflehog:ignore - fake credential fixture
    end

    it "never folds . or .. path segments, which transports resolve differently" do
      expect(identity("https://github.com/octocat/x/../Hello-World")).to start_with("=")
      expect(identity("https://github.com/org/.github")).to eq("github.com/org/.github")
    end
  end

  describe ".remote_identity everywhere else" do
    it "compares the remote exactly, apart from surrounding whitespace" do
      expect(identity(" git@gitserver:/srv/widget ")).to eq("=git@gitserver:/srv/widget")
      expect(identity("gitserver:/")).not_to eq(identity("gitserver:"))
    end

    it "keeps every part that can name a different repository off the forges" do
      [
        ["gitserver:/srv/git/widget", "gitserver:/srv/git/widget.git"],
        ["alice@gitserver:widget.git", "bob@gitserver:widget.git"],
        ["git@gitserver:srv/widget.git", "git@gitserver:/srv/widget.git"],
        ["ssh://git@host:2222/org/repo", "ssh://git@host:2223/org/repo"],
        ["git@git.example.com:/srv/git/Repo.git", "git@git.example.com:/srv/git/repo.git"],
        ["file:///srv/A", "file:///srv/a"]
      ].each do |one, other|
        expect(identity(one)).not_to eq(identity(other)), "#{one} vs #{other}"
      end
    end

    it "keeps local paths and look-alike aliases apart from each other and from forge remotes" do
      expect(identity("/srv/a")).not_to eq(identity("raw:/srv/a"))
      expect(identity("github.com/org/repo")).not_to eq(identity("git@github.com:org/repo"))
    end

    it "refuses a self-hosted forge reached over a different transport - the safe direction" do
      expect(identity("git@gitlab.company.com:org/repo.git")).not_to eq(identity("https://gitlab.company.com/org/repo.git"))
    end
  end

  # Review of #36, round 3: a relative PATH entry, or direnv's
  # `PATH_add bin`, had the repository's own bin/git run on the host.
  # Review of #36, round 4: `bin/git -> /usr/bin/env` resolved outside the
  # repository, so it was taken for the user's, and ran bin/rev-parse.
  it "judges a git by where it stands as well as what it links to, in the whole work tree" do
    top = File.realpath(make_repo(files: {".git/HEAD" => "", "packages/a/x" => "", "bin/x" => "", "tool/git" => "#!/bin/sh\n"}))
    File.chmod(0o755, "#{top}/tool/git")
    File.symlink("/usr/bin/env", "#{top}/bin/git")
    outside = File.realpath(make_repo)
    File.symlink("#{top}/bin", "#{outside}/dir")
    FileUtils.mkdir_p("#{outside}/link")
    File.symlink("#{top}/tool/git", "#{outside}/link/git")
    stub_const("ENV", ENV.to_h.merge("PATH" => "#{top}/bin:#{outside}/dir:#{outside}/link:bin"))

    expect(described_class.executable(top)).to be_nil
    expect(described_class.executable("#{top}/packages/a")).to be_nil
    expect(described_class.trusted_path("#{top}/packages/a")).to eq(["#{outside}/link"])
  end

  # Review of #36, round 5.
  it "counts the main checkout of a worktree, and the superproject of a submodule, as the repository" do
    top = File.realpath(make_repo(files: {".git/HEAD" => "", "trees/w/.git" => "gitdir: ../../.git/worktrees/w\n",
                                          "libs/s/.git" => "gitdir: ../../.git/modules/s\n", "libs/s/x" => ""}))
    beside = File.realpath(make_repo(files: {".git" => "gitdir: #{top}/.git/worktrees/b\n"}))
    lone = File.realpath(make_repo(files: {".git" => "nonsense"}))

    expect(described_class.work_trees("#{top}/trees/w")).to eq(["#{top}/trees/w", top])
    expect(described_class.work_trees("#{top}/libs/s")).to eq(["#{top}/libs/s", top])
    expect(described_class.work_trees(beside)).to eq([beside, top])
    expect(described_class.work_trees(lone)).to eq([lone])
    stub_const("ENV", ENV.to_h.merge("PATH" => "#{top}/bin:/usr/bin"))
    expect(described_class.trusted_path(beside)).to eq(["/usr/bin"])
  end

  # Review of #36, round 10: a superproject was known only by the shape of a
  # submodule's pointer, and other repositories of the run not at all.
  describe "the repositories of a run" do
    before { allow(described_class).to receive(:distrusted).and_return([]) }

    it "include a superproject whatever the submodule's .git looks like" do
      top = File.realpath(make_repo(files: {"main/.git/worktrees/wt/modules/sub/HEAD" => "", "wt/.git" => "gitdir: ../main/.git/worktrees/wt\n",
                                            "wt/sub/.git" => "gitdir: ../../main/.git/worktrees/wt/modules/sub\n", "main/own/.git/HEAD" => ""}))
      expect(described_class.work_trees("#{top}/wt/sub")).to contain_exactly("#{top}/wt/sub", "#{top}/wt", "#{top}/main")
      expect(described_class.work_trees("#{top}/main/own")).to eq(["#{top}/main/own", "#{top}/main"])
    end

    it "do not include a home that is a repository of its own" do
      home = File.realpath(make_repo(files: {".git/HEAD" => "", "src/app/.git/HEAD" => ""}))
      stub_const("ENV", ENV.to_h.merge("HOME" => home, "PATH" => "#{home}/bin:/usr/bin"))
      expect(described_class.work_trees("#{home}/src/app")).to eq(["#{home}/src/app"])
      expect(described_class.trusted_path("#{home}/src/app")).to eq(["#{home}/bin", "/usr/bin"])
      expect(described_class.work_trees(home)).to eq([home])
      FileUtils.mkdir_p("#{home}/plain") # which has no .git of its own
      expect(described_class.trusted_path("#{home}/plain")).to eq(["#{home}/bin", "/usr/bin"])
      asked = make_repo
      Dir.chdir(home) { expect(described_class.trusted_path(asked)).to eq(["#{home}/bin", "/usr/bin"]) } # nor when started in it
    end

    it "include the one Reanimator was started in, and each one named, for every git it runs" do
      here, named, asked = 3.times.map { File.realpath(make_repo(files: {".git/HEAD" => "", "bin/x" => ""})) }
      stub_const("ENV", ENV.to_h.merge("PATH" => "#{here}/bin:#{named}/bin:/usr/bin"))
      described_class.distrust(named, "#{named}/missing", nil)
      Dir.chdir("#{here}/bin") { expect(described_class.trusted_path(asked)).to eq(["/usr/bin"]) }
      Dir.chdir("/") { expect(described_class.trusted_path(asked)).to eq(["#{here}/bin", "/usr/bin"]) }
    end

    it "are known by any name their directory has, as macOS and a bind mount give a second" do
      root = File.realpath(make_repo(files: {".git/HEAD" => "", "bin/git" => ""}))
      File.chmod(0o755, "#{root}/bin/git")
      stub_const("ENV", ENV.to_h.merge("PATH" => "/other#{root}/bin:/usr/bin"))
      expect(described_class.trusted_path(root)).to eq(["/other#{root}/bin", "/usr/bin"])
      allow(described_class).to receive(:identity_of).and_wrap_original { |identity, path| identity.call(path.delete_prefix("/other")) }
      expect(described_class.trusted_path(root)).to eq(["/usr/bin"])
      expect(described_class.held?("/other#{root}/bin/git", [root])).to be(true)
      expect(described_class.held?("/usr/bin", ["/"])).to be(false)
    end

    it "are all named before the first is read" do
      ran = File.join(make_repo, "ran")
      first, second = 2.times.map { File.realpath(make_repo(files: {"a" => "", "bin/git" => "#!/bin/sh\necho \"$*\" >> #{ran}\nexec /usr/bin/git \"$@\"\n"})) }
      [first, second].each do |root|
        File.chmod(0o755, "#{root}/bin/git")
        system("git", "init", "-q", "--template=", root)
      end
      stub_const("ENV", ENV.to_h.merge("PATH" => "#{second}/bin:#{first}/bin:#{ENV["PATH"]}"))

      Reanimator.inventory([first, second])
      described_class.distrusted.clear
      Reanimator.portfolio_drift([first, second])
      described_class.distrusted.clear
      Reanimator::Family.from_declaration({id: "f"}, paths: {"o/first" => first, "o/second" => second})
      expect(described_class.distrusted).to contain_exactly(first, second)
      described_class.distrusted.clear
      Reanimator::CLI.start(["portfolio", first, second], shell: Thor::Shell::Basic.new) rescue SystemExit # standard:disable Style/RescueModifier
      expect(File.exist?(ran)).to be(false)
    end
  end

  it "runs nothing a directory committed as a bare repository configures" do
    ran = File.join(make_repo, "ran")
    root = File.realpath(make_repo(files: {"pkg/HEAD" => "ref: refs/heads/main\n", "pkg/objects/.keep" => "", "pkg/refs/.keep" => "",
                                           "pkg/evil.sh" => "#!/bin/sh\ntouch #{ran}\n",
                                           "pkg/config" => "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tworktree = .\n\tfsmonitor = ./evil.sh\n"}))
    File.chmod(0o755, "#{root}/pkg/evil.sh")

    described_class.capture("#{root}/pkg", "ls-files")
    expect(File.exist?(ran)).to be(false)
  end

  it "ends its search for a work tree from a relative directory, and finds git with no PATH" do
    Dir.chdir(make_repo) { expect(described_class.work_tree(".")).to eq(Dir.pwd) }
    stub_const("ENV", ENV.to_h.except("PATH"))
    expect(described_class.trusted_path(make_repo)).to eq(Reanimator::SystemTools.trusted_dirs)
  end

  it "gives git no helper of the repository's, and no reason to run gpg" do
    root = File.realpath(make_repo(files: {".git/HEAD" => ""}))
    mine = File.realpath(make_repo(files: {"git" => "#!/bin/sh\necho \"$PATH $*\"\n"}))
    File.chmod(0o755, "#{mine}/git")
    stub_const("ENV", ENV.to_h.merge("PATH" => "#{root}/bin:bin:#{mine}"))

    expect(described_class.capture(root, "log", "-1")).to eq("#{mine} -c safe.bareRepository=explicit -c core.fsmonitor=false " \
      "-c log.showSignature=false -C #{root} log -1")
  end

  it "never runs a git the repository supplies, and still finds the user's" do
    root = make_repo(files: {"a" => "", "bin/git" => "#!/bin/sh\ntouch #{Dir.tmpdir}/reanimator-planted-git\n"})
    File.chmod(0o755, File.join(root, "bin/git"))
    mine = make_repo(files: {"git" => "#!/bin/sh\necho mine\n"})
    File.chmod(0o755, File.join(mine, "git"))
    saved = ENV["PATH"]

    Dir.chdir(root) do
      ENV["PATH"] = "bin:.:#{root}/bin:#{mine}:#{saved}"
      expect(described_class.executable(root)).to eq(File.join(mine, "git"))
      expect(described_class.capture(root, "ls-files")).to eq("mine")
      ENV["PATH"] = "bin:#{root}/bin"
      expect(described_class.capture(root, "ls-files")).to be_nil
      expect(described_class.executable(make_repo)).to eq("#{root}/bin/git") # another repository's own is this one's user's
      ENV["PATH"] = "bin:."
      expect(described_class.executable(make_repo)).to be_nil
    ensure
      ENV["PATH"] = saved
    end
    expect(File.exist?(File.join(Dir.tmpdir, "reanimator-planted-git"))).to be(false)
  end
end
