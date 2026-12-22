# frozen_string_literal: true

RSpec.describe Reanimator::Isolation do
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
    expect(Reanimator.logger).to have_received(:warn).with(%r{Left the declared secret\(s\) config/master.key, certs, real.key, home/.token out})
    expect(File.read("#{root}/config/master.key")).to eq("K")
  end

  it "keeps the tools on a PATH directory in the checkout working from the copy" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {".venv/bin/pytest" => "", "shims/ruby" => "", "docs/x" => "", "bin/data" => "plain\n"}))
    File.write("#{root}/.venv/bin/pytest", "#!#{root}/.venv/bin/python3\nimport x\n")
    File.write("#{root}/shims/ruby", "#!/bin/sh\nexec \"#{root}/libexec/rbenv\" exec \"$@\"\n")
    File.chmod(0o755, "#{root}/.venv/bin/pytest", "#{root}/shims/ruby")
    {".venv/bin/python3" => "/bin/sh", ".venv/bin/python" => "python3", ".venv/bin/hosts" => "/etc/hosts", ".venv/bin/gone" => "/no/such",
     ".venv/bin/own" => "#{root}/shims/ruby", "docs/sh" => "/bin/sh"}.each { |name, target| File.symlink(target, "#{root}/#{name}") }

    tools = make_repo(files: {"mine" => "#!/bin/sh\nexec #{root}/bin/data\n"}) # the user's own, outside the checkout
    described_class.copy(root, env: {"PATH" => "#{tools}:#{root}/.venv/bin:/usr/bin:#{root}/shims:#{root}/bin:#{root}/none"}) do |copy|
      expect(links_in(copy)).to contain_exactly(".venv/bin/python3", ".venv/bin/python", ".venv/bin/own")
      expect(File.realpath("#{copy}/.venv/bin/python")).to eq(File.realpath("/bin/sh"))
      expect(File.readlink("#{copy}/.venv/bin/own")).to eq("#{copy}/shims/ruby")
      expect(File.read("#{copy}/.venv/bin/pytest")).to eq("#!#{copy}/.venv/bin/python3\nimport x\n")
      expect(File.read("#{copy}/shims/ruby")).to include("exec \"#{copy}/libexec/rbenv\"")
      expect(File.executable?("#{copy}/shims/ruby")).to be(true)
      expect(File.read("#{tools}/mine")).to include("exec #{root}/bin/data")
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

  it "points the copy's configs at the copy when the checkout is reached through a link" do
    allow(Reanimator.logger).to receive(:warn)
    root = make_repo(files: {"vendor/bundle/gem.rb" => ""})
    link = File.join(make_repo, "link")
    File.symlink(root, link)
    FileUtils.mkdir_p(File.join(root, ".bundle"))
    File.write(File.join(root, ".bundle/config"), %(BUNDLE_PATH: "#{link}/vendor/bundle"\n))

    [root, link].each do |given|
      described_class.copy(given) do |copy|
        expect(File.read(File.join(copy, ".bundle/config"))).to eq(%(BUNDLE_PATH: "#{copy}/vendor/bundle"\n))
      end
    end
  end

  # Review of #36, round 2: setup-ruby runs `bundle config set --local path
  # $PWD/vendor/bundle`, at the root or in a subdirectory, so the copy's
  # config pointed into the original checkout. It is rewritten to the same
  # directory in the copy, which holds the gems, so nothing of the original
  # need be bound back.
  it "points the copy's Bundler paths at the copy, never the checkout it came from" do
    allow(Reanimator.logger).to receive(:warn)
    root = File.realpath(make_repo(files: {"vendor/bundle/gem.rb" => "", "sub/vendor/bundle/gem.rb" => "", "engines/foo/foo.rb" => ""}))
    {".bundle/config" => %(BUNDLE_PATH: "#{root}/vendor/bundle"\nBUNDLE_GEMFILE: "#{root}/Gemfile"\nBUNDLE_LOCAL__FOO: "#{root}/engines/foo"\n),
     "sub/.bundle/config" => %(BUNDLE_PATH: "#{root}/sub/vendor/bundle"\nBUNDLE_BIN: "#{root}-other/bin"\n),
     "x/.bundle/config" => %(BUNDLE_PATH: "#{root}/../elsewhere"\nBUNDLE_CACHE_PATH: "#{root}"\n)}.each do |path, text|
      FileUtils.mkdir_p(File.dirname(File.join(root, path)))
      File.write(File.join(root, path), text)
    end

    described_class.copy(root) do |copy|
      expect(File.read(File.join(copy, ".bundle/config")))
        .to eq(%(BUNDLE_PATH: "#{copy}/vendor/bundle"\nBUNDLE_GEMFILE: "#{copy}/Gemfile"\nBUNDLE_LOCAL__FOO: "#{copy}/engines/foo"\n))
      expect(File.read(File.join(copy, "sub/.bundle/config"))).to eq(%(BUNDLE_PATH: "#{copy}/sub/vendor/bundle"\nBUNDLE_BIN: "#{root}-other/bin"\n))
      expect(File.read(File.join(copy, "x/.bundle/config"))).to eq(%(BUNDLE_PATH: "#{root}/../elsewhere"\nBUNDLE_CACHE_PATH: "#{copy}"\n))
    end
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
