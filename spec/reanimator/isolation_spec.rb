# frozen_string_literal: true

RSpec.describe Reanimator::Isolation do
  # Every link that leads out may be put back.
  def everywhere = ->(_target) { true }

  def links_in(copy)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: copy).select { |path| File.symlink?(File.join(copy, path)) }
  end

  it "copies links that stay inside the repository, and leaves out every link that leads out" do
    allow(Reanimator.logger).to receive(:warn)
    outside = make_repo(files: {"outside_spec.rb" => "raise 'outside'\n"})
    root = make_repo(files: {"docs/README.md" => "inside", "spec/real_spec.rb" => "true\n", "~/a/.keep" => "", ".github/x/.keep" => ""})
    {
      "README.md" => "docs/README.md",
      "fixtures" => outside,
      "shared" => "../#{File.basename(outside)}",
      "docs/up" => "../../#{File.basename(outside)}",
      ".github/x/out" => outside,
      "escape" => "docs/..",
      "docs/root" => "/",
      "through" => "docs/root/..",
      "dangling" => "nowhere",
      "build" => File.join(root, "build"), # absolute, and not there yet: a write through it would reach the original
      "gone" => "../not-there-yet",
      "home" => "~/a",
      "user" => "~nosuchuser/x", # a missing directory, not a home: no telling where a write would land
      "l" => ".",
      "sneaky" => "#{"l/" * 30}#{"../" * 30}#{root.delete_prefix("/")}/PWNED", # inside as written, out in fact
      "loop_a" => "loop_b",
      "loop_b" => "loop_a",
      "not_a_dir" => "docs/README.md/x"
    }.each { |link, target| File.symlink(target, File.join(root, link)) }

    described_class.copy(root) do |copy|
      expect(links_in(copy)).to contain_exactly("README.md", "escape", "dangling", "home", "l")
      expect(File.read(File.join(copy, "README.md"))).to eq("inside")
      expect(File.directory?(File.join(copy, "spec"))).to be(true)
    end
    expect(Reanimator.logger).to have_received(:warn).with(/Left 13 path\(s\) out .*\.github\/x\/out/)
    expect(File.exist?(File.join(root, "PWNED"))).to be(false)
  end

  it "leaves out a link that climbs back through another link, which a check could turn into a directory" do
    allow(Reanimator.logger).to receive(:warn)
    root = make_repo(files: {"deep/a/b/x/.keep" => ""})
    File.symlink(".", File.join(root, "l"))
    File.symlink("deep/a/b", File.join(root, "tmp"))
    # Inside as written and in fact - l/tmp is deep/a/b, so this is deep/x.log
    # - but once a check replaces tmp with a directory it is ../x.log.
    File.symlink("l/tmp/../../x.log", File.join(root, "out.log"))
    File.symlink("l/tmp/x/../../../y", File.join(root, "later_climb")) # the link is two parts before the ..
    File.symlink("deep/a/../a/b", File.join(root, "plain_climb"))

    described_class.copy(root) do |copy|
      expect(links_in(copy)).to contain_exactly("l", "tmp", "plain_climb")
    end
  end

  it "leaves out a nested worktree's .git file, which points back at the original repository" do
    allow(Reanimator.logger).to receive(:warn)
    root = make_repo(files: {"worktrees/feature/.git" => "gitdir: /original/.git/worktrees/feature\n", "vendor/lib/.git/HEAD" => "ref\n"})

    described_class.copy(root) do |copy|
      expect(File.exist?(File.join(copy, "worktrees/feature/.git"))).to be(false)
      expect(File.exist?(File.join(copy, "vendor/lib/.git/HEAD"))).to be(true) # a nested repository of its own
    end
    expect(Reanimator.logger).to have_received(:warn).with(%r{worktrees/feature/\.git})
  end

  # Without BUNDLE_APP_CONFIG, `bundle config set --local github.com
  # user:token` writes the checkout's own .bundle/config, untracked, and the
  # copy took it along for the check to read.
  it "leaves Bundler source credentials out of every .bundle/config it copies, and keeps the settings" do
    allow(Reanimator.logger).to receive(:warn)
    config = %(---\nBUNDLE_PATH: "vendor/bundle"\nBUNDLE_GITHUB__COM: "x:APPTOKEN"\n)
    root = make_repo(files: {".bundle/config" => config, "engines/admin/.bundle/config" => config, "a" => "x"})

    described_class.copy(root) do |copy|
      [".bundle/config", "engines/admin/.bundle/config"].each do |path|
        expect(File.read(File.join(copy, path))).to eq(%(---\nBUNDLE_PATH: "vendor/bundle"\n))
      end
    end
    expect(File.read(File.join(root, ".bundle/config"))).to eq(config)
    expect(Reanimator.logger).to have_received(:warn).with(%r{\A(?!.*APPTOKEN).*engines/admin/\.bundle/config}m)
  end

  # Review of #36: hidden directories, a relative BUNDLE_APP_CONFIG, a
  # cached git source under vendor/bundle and a linked config all kept the
  # token, and a NUL byte or a huge file was read whole or crashed.
  it "leaves the credential out of every file Bundler keeps one in, however the copy holds it" do
    allow(Reanimator.logger).to receive(:warn)
    config = %(---\nBUNDLE_PATH: "vendor/bundle"\nBUNDLE_GITHUB__COM: "x:APPTOKEN"\n)
    root = make_repo(files: {
      ".tools/lint/.bundle/config" => config, "ci-bundle/config" => config, "shared/bundle.yml" => config,
      "vendor/bundle/ruby/3.4.0/cache/bundler/git/foo-1/config" => "[remote \"o\"]\n\turl = https://x:APPTOKEN@h/foo.git\n",  # trufflehog:ignore - fake credential fixture
      "nul/.bundle/config" => "BUNDLE_PATH: \"a\0b\"\nBUNDLE_X__COM: \"x:APPTOKEN\"\n"
    })
    FileUtils.mkdir_p(File.join(root, "linked/.bundle"))
    File.symlink("../../shared/bundle.yml", File.join(root, "linked/.bundle/config"))

    described_class.copy(root, app_config: "ci-bundle") do |copy|
      tokens = Dir.glob("**/*", File::FNM_DOTMATCH, base: copy).select { |path| File.file?(File.join(copy, path)) }
        .select { |path| File.read(File.join(copy, path)).include?("APPTOKEN") }
      expect(tokens).to be_empty # what the link pointed at included
      expect(File.read(File.join(copy, "shared/bundle.yml"))).to eq(%(---\nBUNDLE_PATH: "vendor/bundle"\n))
      expect(File.symlink?(File.join(copy, "linked/.bundle/config"))).to be(false)
      expect(File.read(File.join(copy, "linked/.bundle/config"))).to eq(%(---\nBUNDLE_PATH: "vendor/bundle"\n))
      expect(File.read(File.join(copy, "ci-bundle/config"))).to eq(%(---\nBUNDLE_PATH: "vendor/bundle"\n))
      expect(File.read(File.join(copy, "nul/.bundle/config"))).to eq("")
    end
  end

  # Review of #36, round 12: such a link was judged to lead outside when it
  # was dropped, and inside when it was put back, and its end not filtered.
  it "leaves the credential out of what a link that leaves the checkout and comes back leads to" do
    allow(Reanimator.logger).to receive(:warn)
    config = %(BUNDLE_JOBS: "4"\nBUNDLE_X__COM: "x:APPTOKEN"\n)
    git = "[remote \"o\"]\n\turl = https://x:APPTOKEN@h/foo.git\n" # trufflehog:ignore - fake credential fixture
    root = File.realpath(make_repo(files: {"settings" => config, "other" => config, "ci-settings" => "# ours\n#{config}", "remote" => git, ".bundle/x" => "", "a/.bundle/x" => "", "ci/x" => "", "clone/HEAD" => "ref"}))
    {".bundle/config" => "../../#{File.basename(root)}/settings", "a/.bundle/config" => "#{root}/other", "ci/config" => "#{root}/ci-settings", "clone/config" => "#{root}/remote"}
      .each { |link, target| File.symlink(target, "#{root}/#{link}") }

    [nil, ->(_) { true }].each do |links_out|
      described_class.copy(root, app_config: "ci", links_out: links_out) do |copy|
        expect(%w[settings other ci-settings].map { |name| File.read("#{copy}/#{name}") }).to all(eq(%(BUNDLE_JOBS: "4"\n)))
        expect(File.read("#{copy}/remote")).to eq("[remote \"o\"]\n\turl = https://h/foo.git\n")
      end
    end
    expect(File.read("#{root}/settings")).to eq(config)
  end

  it "leaves the credential out of the files beside a loop of links, which it survives" do
    allow(Reanimator.logger).to receive(:warn)
    config = %(BUNDLE_X__COM: "x:APPTOKEN"\n)
    git = "[http]\n\textraheader = APPTOKEN\n"
    root = File.realpath(make_repo(files: {"s1" => config, "s2" => git, "a/.bundle/x" => "", "v/cache/bundler/git/g-1/x" => "", "loops/x" => ""}))
    {"a/.bundle/config" => "#{root}/s1", "v/cache/bundler/git/g-1/config" => "#{root}/s2", "v/cache/bundler/git/bad" => "bad",
     "loops/.bundle" => ".bundle", "loops/cache" => "cache", "loops/config" => "config", "loops/ci" => "ci"}.each { |link, target| File.symlink(target, "#{root}/#{link}") }

    described_class.copy(root, app_config: "ci") do |copy|
      expect(File.read("#{copy}/s1")).to eq("")
      expect(File.read("#{copy}/s2")).to eq("[http]\n")
    end
  end

  # Review of #36, round 3: these kept a token, or stopped every run.
  it "leaves the credential out of a bare clone in vendor/cache, a nested checkout and a read-only config" do
    allow(Reanimator.logger).to receive(:warn)
    git = "[remote \"o\"]\n\turl = https://x:APPTOKEN@h/foo.git\n\textraheader = AUTHORIZATION: APPTOKEN\n" # trufflehog:ignore - fake credential fixture
    root = make_repo(files: {"vendor/cache/foo-abc/config" => git, "vendor/cache/foo-abc/HEAD" => "ref: refs/heads/main\n",
                             "other/.git/config" => git, "other/.git/HEAD" => "ref: refs/heads/main\n",
                             ".bundle/config" => %(BUNDLE_JOBS: "4"\nBUNDLE_X__COM: "x:APPTOKEN"\n)})
    File.chmod(0o400, File.join(root, ".bundle/config"))

    described_class.copy(root) do |copy|
      files = Dir.glob("**/*", File::FNM_DOTMATCH, base: copy).map { |path| File.join(copy, path) }.select { |path| File.file?(path) }
      expect(files.map { |path| File.read(path) }.join).not_to include("APPTOKEN")
      expect(File.read(File.join(copy, ".bundle/config"))).to eq(%(BUNDLE_JOBS: "4"\n))
      expect(File.stat(File.join(copy, ".bundle/config")).mode & 0o777).to eq(0o400)
    end
  end

  it "treats a file the environment names in the checkout as it would the file on the host" do
    allow(Reanimator.logger).to receive(:warn)
    git = "[remote \"o\"]\n\turl = https://x:APPTOKEN@h/foo.git\n" # trufflehog:ignore - fake credential fixture
    root = make_repo(files: {
      "user.yml" => %(BUNDLE_JOBS: "4"\nBUNDLE_X__COM: "x:APPTOKEN"\n), "rc" => ":sources: [APPTOKEN]\n", "xdg/gem/gemrc" => "APPTOKEN",
      "gems/credentials" => "APPTOKEN", "data/gem/credentials" => "APPTOKEN", "cache/git/foo-1/config" => git,
      "home/.netrc" => "APPTOKEN", "home/.gem/credentials" => "APPTOKEN", "credentials" => "the repository's own"
    })
    env = {"BUNDLE_USER_CONFIG" => "user.yml", "GEMRC" => "rc", "XDG_CONFIG_HOME" => "xdg", "GEM_HOME" => "gems", "XDG_DATA_HOME" => "data",
           "BUNDLE_USER_CACHE" => "cache", "HOME" => "home"}.transform_values { |path| File.join(root, path) }

    described_class.copy(root, env: env) do |copy|
      left = Dir.glob("**/*", File::FNM_DOTMATCH, base: copy).select { |path| File.file?(File.join(copy, path)) }
      expect(left).to contain_exactly("user.yml", "rc", "xdg/gem/gemrc", "cache/git/foo-1/config", "credentials")
      expect(left.map { |path| File.read(File.join(copy, path)) }.join).not_to include("APPTOKEN")
      expect(File.read(File.join(copy, "user.yml"))).to eq(%(BUNDLE_JOBS: "4"\n))
      expect(File.read(File.join(copy, "rc"))).to eq("--- {}\n")
    end
    expect(File.read(File.join(root, "home/.netrc"))).to eq("APPTOKEN")
  end

  # Review of #36, round 5: masked in the copy, a secret could be moved from
  # under its mask by one check and read by the next.
  it "leaves a declared secret in the checkout out of the copy, however it is named" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {"config/master.key" => "K", "certs/a.pem" => "K", "real.key" => "K", "home/.token" => "K", "keep" => "x"}))
    File.symlink("real.key", File.join(root, "link.key"))
    link = File.join(make_repo, "link")
    File.symlink(root, link)
    secrets = Reanimator::Secrets.new(paths: ["#{link}/config/master.key", "#{root}/certs", "#{root}/link.key", "~/.token", "#{root}/none", root])

    described_class.copy(root, secrets: secrets, env: {"HOME" => "#{root}/home"}) do |copy|
      files = Dir.glob("**/*", File::FNM_DOTMATCH, base: copy).select { |path| File.file?(File.join(copy, path)) }
      expect(files).to eq(["keep"])
    end
    expect(Reanimator.logger).to have_received(:warn).with(%r{Left the declared secret\(s\) config/master.key, home/.token, certs, real.key, link.key out})
    expect(Reanimator.logger).not_to have_received(:warn).with(/Rewrote/)
    expect(File.read("#{root}/config/master.key")).to eq("K")
  end

  # A confined check runs in the copy at the checkout's path, where these
  # links lead where they led; an unconfined one never gets them.
  it "puts back each link that leads out to where a check can read, as it was written, only when asked to" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {".venv/bin/tool" => "#!x\n", "a/keep" => "", "secret" => "K"}))
    links = {".venv/bin/python3" => "/bin/sh", ".venv/bin/python" => "python3", "own" => "#{root}/a", "vendor" => "/usr", "a/up" => "../../../../../../../../../../../../usr/bin"}
    links.merge("gone" => "/no/such", "tmp" => "/etc").each { |name, target| File.symlink(target, "#{root}/#{name}") }

    described_class.copy(root, links_out: ->(target) { target != File.realpath("/etc") }) do |copy|
      expect(links_in(copy).to_h { |name| [name, File.readlink("#{copy}/#{name}")] }).to eq(links)
    end
    expect(Reanimator.logger).to have_received(:warn).with(/5 link\(s\) lead outside the repository, and the check can read what they lead to, not write it: /)
    expect(Reanimator.logger).to have_received(:warn).with(/Left 2 path\(s\) out .*: gone, tmp\z/)

    described_class.copy(root) do |first| # a repair's copy, and the copy of it that is graded
      described_class.copy(first, links_out: everywhere, links_of: root) { |copy| expect(links_in(copy)).to match_array(links.keys + ["tmp"]) }
    end
    described_class.copy(root) { |copy| expect(links_in(copy)).to be_empty }
  end

  # Review of #36, round 7: the directory was removed first, and then the
  # file in it could not be found in the copy.
  it "leaves out a declared directory and a file in it, in either order" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {"config/secrets/prod.key" => "K", "config/x" => ""}))
    paths = ["#{root}/config/secrets", "#{root}/config/secrets/prod.key"]
    [paths, paths.reverse].each do |order|
      described_class.copy(root, secrets: Reanimator::Secrets.new(paths: order)) { |copy| expect(Dir.children("#{copy}/config")).to eq(["x"]) }
    end
  end

  # Review of #36, round 8.
  it "leaves out a declared directory that holds a link out, and a secret by both of its names" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {"config/secrets/x" => "K", "rel1/key" => "K", "y" => ""}))
    File.symlink("/etc/hosts", "#{root}/config/secrets/master.key")
    File.symlink("/etc/hosts", "#{root}/hosts")
    File.symlink("rel1", "#{root}/cur")
    described_class.copy(root, links_out: everywhere, secrets: Reanimator::Secrets.new(paths: ["#{root}/config/secrets", "#{root}/cur/key"])) do |copy|
      expect(Dir.children("#{copy}/config")).to be_empty
      expect(Dir.children("#{copy}/rel1")).to be_empty
      expect(links_in(copy)).to contain_exactly("hosts", "cur")
    end
    expect(Reanimator.logger).to have_received(:warn).with(/\A1 link\(s\) lead outside .*: hosts\z/)
  end

  it "reads ~/ as the account's home when HOME is set to nothing" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {"home/tok" => "K", "x" => ""}))
    allow(Reanimator::Confinement::Linux).to receive(:homes).and_return(["#{root}/home"])
    described_class.copy(root, env: {"HOME" => ""}, secrets: Reanimator::Secrets.new(paths: ["~/tok"])) do |copy|
      expect(File.exist?("#{copy}/home/tok")).to be(false)
    end
  end

  it "makes no copy under /dev, which confinement replaces" do
    checkout, copied = make_repo(files: {"tmp/x" => ""}), make_repo(files: {"a" => ""})
    allow(Dir).to receive(:tmpdir).and_return("/dev")
    expect(described_class.temporary_directory(Dir.pwd)).to eq("/tmp")

    allow(Dir).to receive(:tmpdir).and_return("#{checkout}/tmp") # nor in the checkout a copy was copied from
    described_class.copy(copied, links_of: checkout) { |copy| expect(File.dirname(copy)).to eq("/tmp") }
  end

  it "makes no copy inside a checkout that is itself a temporary directory" do
    tmp = File.realpath("/tmp")
    allow(Dir).to receive(:tmpdir).and_return("/tmp")
    expect(described_class.temporary_directory(tmp)).to eq("/var/tmp")
    expect { described_class.temporary_directory("/") }.to raise_error(Reanimator::PolicyViolation, /holds every temporary directory/)
  end

  # Review of #36, round 11: a copy never has a .git, so its links were
  # taken for ones the first copy was made without.
  it "gives a copy of a copy none of the links of the checkout's .git" do
    allow(Reanimator.logger).to receive(:warn)
    checkout, copied = make_repo(files: {".git/hooks/x" => "", "a" => ""}), make_repo(files: {"a" => ""})
    ["#{checkout}/.git/hooks/post", "#{checkout}/out"].each { |link| File.symlink("/usr", link) }
    linked = make_repo(files: {"a" => ""})
    File.symlink("#{checkout}/.git", "#{linked}/.git")

    expect(described_class.links_missing(copied, checkout)).to eq("out" => "/usr")
    expect(described_class.links_missing(copied, linked)).to eq({})
  end

  it "puts back a link whose name is not in the locale's encoding, in a checkout whose name is not either" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.join(File.realpath(make_repo), "jos\u00e9")
    FileUtils.mkdir_p(root)
    File.symlink("/usr", "#{root}/ou\u00e9")
    allow(Dir).to receive(:glob).and_wrap_original { |glob, *args, **options| glob.call(*args, **options).map(&:b) }
    described_class.copy(root, links_out: ->(_) { true }) { |copy| expect(File.readlink("#{copy}/ou\u00e9")).to eq("/usr") }
    expect(described_class.links_missing(make_repo, root).values).to eq(["/usr"])
  end

  it "names files in a warning whatever their encodings" do
    expect(described_class.names(["caf\u00e9", "caf\xE9", "caf\xE9".b, "\e[31m"])).to eq("caf\u00e9, caf?, ?[31m")
  end

  # Review of #36, round 6: a link that dangled in the checkout and resolved
  # in the copy had a directory of the user's deleted as a declared secret,
  # and `bin/config` linked to a user's program had it emptied as a git
  # config. All of this runs on the host, before any confinement.
  it "changes nothing outside the copy, whatever the repository's links lead to" do
    allow(Reanimator.logger).to receive(:warn)
    outside = File.realpath(make_repo(files: {"dir/deep/file" => "mine", "program" => "BUNDLE_X__COM: \"T\"\n\0", "text" => "#!/bin/sh\n# url = https://u:p@h/\n", # trufflehog:ignore - fake credential fixture
                                              "config" => %(BUNDLE_X__COM: "x:T"\n), "HEAD" => "ref"}))
    File.chmod(0o755, "#{outside}/program", "#{outside}/text")
    # Out of a copy, which stands in Dir.tmpdir, to /. The checkout stands
    # deeper, so such a link dangles there and resolves only in the copy.
    from_copy = File.realpath(Dir.tmpdir).split("/").drop(1).map { ".." }.join("/")
    targets = [outside, "#{outside}/dir", "#{outside}/program", "#{outside}/text", "#{outside}/config"]
    ways = targets.flat_map { |target| [target, "../#{from_copy}#{target}", "../../#{from_copy}#{target}", "../../../#{from_copy}#{target}"] }
    places = ["bin/config", "bin/tool", "venv/bin/config", "venv/bin/python", ".bundle/config", "n/.bundle", "vendor/cache/g/config", "esc", "a/esc", "gems", "rc", ".netrc"]

    snapshot = -> { Dir.glob("**/*", base: outside).to_h { |path| [path, [File.stat("#{outside}/#{path}").mode, File.file?("#{outside}/#{path}") && File.binread("#{outside}/#{path}")]] } }
    before = snapshot.call
    ways.each do |target|
      root = "#{File.realpath(make_repo)}/much/deeper"
      %w[bin/HEAD vendor/cache/g/HEAD venv/pyvenv.cfg venv/bin/HEAD keep].each do |path|
        FileUtils.mkdir_p(File.dirname("#{root}/#{path}"))
        FileUtils.touch("#{root}/#{path}")
      end
      places.each do |place|
        FileUtils.mkdir_p(File.dirname("#{root}/#{place}"))
        File.symlink(target, "#{root}/#{place}")
      end
      secrets = places.flat_map { |place| [place, "#{place}/dir", "#{place}/deep", "#{place}/file"] }.map { |path| "#{root}/#{path}" }
      env = {"PATH" => "#{root}/bin:#{root}/esc:#{root}/venv/bin", "HOME" => root, "GEM_HOME" => "#{root}/gems", "GEMRC" => "#{root}/rc:#{root}/esc/text",
             "BUNDLE_APP_CONFIG" => "#{root}/esc", "BUNDLE_USER_CONFIG" => "#{root}/a/esc/config", "XDG_DATA_HOME" => "#{root}/esc"}
      [everywhere, nil].each do |links_out|
        described_class.copy(root, env: env, secrets: Reanimator::Secrets.new(paths: secrets), links_out: links_out) do |copy|
          expect(File.exist?("#{copy}/keep")).to be(true)
          contents = Dir.glob("**/*", File::FNM_DOTMATCH, base: copy).map { |path| "#{copy}/#{path}" }.select { |path| File.file?(path) && !File.symlink?(path) }
          expect(contents.map { |path| File.binread(path) }.join).not_to include("T\"", "mine") # nor is any of it copied in
        end
      end
      expect(snapshot.call).to eq(before), "changed by #{target}"
    end
  end

  it "refuses to remove or replace anything outside the copy" do
    copy = make_repo(files: {"in" => "x"})
    outside = make_repo(files: {"file" => "mine"})
    File.symlink(outside, "#{copy}/out")

    [["#{outside}/file"], ["#{copy}/out/file"], [copy], ["#{copy}/../x"]].flatten.each do |path|
      expect { described_class.remove(path, copy) }.to raise_error(Reanimator::PolicyViolation)
      expect { described_class.replace(path, "", copy) }.to raise_error(Reanimator::PolicyViolation)
    end
    described_class.remove("#{copy}/out", copy) # the link itself is in the copy
    expect(File.read("#{outside}/file")).to eq("mine")
  end

  it "takes environment values that are not text, or name nobody's home" do
    root = File.realpath(make_repo(files: {"a" => ""}))
    env = {"PATH" => "/caf\xE9:#{root}/bin", "BUNDLE_APP_CONFIG" => "caf\xE9", "GEMRC" => "~nosuchuser/x:/caf\xE9", "BUNDLE_USER_CONFIG" => "~nosuchuser/y"}
    [env, env.merge("BUNDLE_APP_CONFIG" => "~nosuchuser/z")].each do |odd|
      described_class.copy(root, env: odd) { |copy| expect(File.exist?("#{copy}/a")).to be(true) }
    end
  end

  it "takes a relative checkout, never copies into it, and prints no name's escape sequences" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {"tmp/x" => "", "a\e[31m/.bundle/config" => %(BUNDLE_X__COM: "T"\n)}))
    allow(Dir).to receive(:tmpdir).and_return("#{root}/tmp")
    Dir.chdir(root) do
      described_class.copy(".") do |copy|
        expect(copy).to start_with("/tmp/")
        expect(File.exist?("#{copy}/tmp/x")).to be(true)
      end
    end
    expect(Reanimator.logger).to have_received(:warn).with(satisfy { |line| line.include?("a?[31m/.bundle/config") && !line.include?("\e") })
  end

  it "leaves no copy behind when interrupted" do
    allow(FileUtils).to receive(:cp_r).and_raise(Interrupt)
    before = Dir.glob(File.join(Dir.tmpdir, "reanimator-iso*"))

    expect { described_class.copy(make_repo(files: {"a" => "x"})) { nil } }.to raise_error(Interrupt)
    expect(Dir.glob(File.join(Dir.tmpdir, "reanimator-iso*"))).to match_array(before)
  end

  it "leaves no copy behind when copying fails" do
    root = make_repo(files: {"locked/secret" => "x"})
    File.chmod(0o000, File.join(root, "locked"))
    before = Dir.glob(File.join(Dir.tmpdir, "reanimator-iso*"))

    expect { described_class.copy(root) { nil } }.to raise_error(Errno::EACCES)
    expect(Dir.glob(File.join(Dir.tmpdir, "reanimator-iso*"))).to match_array(before)
  ensure
    File.chmod(0o755, File.join(root, "locked")) if root
  end
end
