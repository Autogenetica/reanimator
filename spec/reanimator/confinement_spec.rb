# frozen_string_literal: true

# Section 12 and ADR-010: an executed check is confined to its disposable
# workspace where the host can prove it, refused where the posture requires
# it and it cannot be proven, and run unconfined - and said so - only where
# confinement is best effort.
RSpec.describe Reanimator::Confinement do
  def posture(name) = Reanimator::SecurityPosture[name]

  def proven = ->(_net) { described_class::Proof.new(backend: Reanimator::Confinement::Linux) }

  def unproven(why = "unprivileged user namespaces are unavailable")
    ->(_net) { described_class::Proof.new(failure: why) }
  end

  describe ".for" do
    it "confines when the host proves it, whatever the posture" do
      %i[strict local balanced custom].each do |name|
        decision = described_class.for(posture(name), proof: proven)

        expect(decision).to be_confined
        expect(decision.backend).to eq(Reanimator::Confinement::Linux)
        expect(decision.reason).to include("confined to its workspace")
      end
    end

    it "refuses under strict and local when confinement cannot be proven, saying why" do
      %i[strict local].each do |name|
        decision = described_class.for(posture(name), proof: unproven)

        expect(decision).to be_refused
        expect(decision.reason).to eq("the #{name} posture requires checks confined to their workspace and this " \
          "runner cannot prove it (unprivileged user namespaces are unavailable)")
      end
    end

    it "refuses under balanced and custom too, saying what the flag would do" do
      %i[balanced custom].each do |name|
        decision = described_class.for(posture(name), proof: unproven("no Linux namespaces on arm64-darwin"))

        expect(decision).to be_refused
        expect(decision.reason).to eq("this runner cannot prove that checks are confined to their workspace (no Linux namespaces on " \
          "arm64-darwin); reanimator --allow-unconfined COMMAND runs them anyway: checks then run as you, able to read your home directory and " \
          "Reanimator's own environment, write outside their copy, signal your processes, and leave running a process that left their " \
          "session or outlived a Reanimator killed outright")
      end
      allow(Process).to receive(:uid).and_return(0)
      expect(described_class.for(posture(:balanced), proof: unproven).reason).to include("checks then run as root with full capabilities, able to read and change anything on this host")
    end

    # Review of #40: only the dangerous way out was named.
    it "names what would let the host confine before the way to do without" do
      restricted = unproven("unshare: unshare failed: Operation not permitted")
      %i[balanced strict].each { |name| expect(described_class.for(posture(name), proof: restricted).reason).to include("on Ubuntu: sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0") }
      expect(described_class.for(posture(:balanced), proof: restricted).reason).to match(/sysctl.*--allow-unconfined/)
      ["unshare: write failed /proc/self/uid_map: Operation not permitted", "unshare: cannot change root filesystem propagation: Permission denied"].each do |ubuntu|
        expect(described_class.for(posture(:balanced), proof: unproven(ubuntu)).reason).to include("sysctl")
      end
      ["no Linux namespaces on arm64-darwin", "unshare not found in a root-owned system directory"].each do |other|
        expect(described_class.for(posture(:balanced), proof: unproven(other)).reason).not_to include("sysctl")
      end
      stub_const("RUBY_PLATFORM", "x86_64-linux")
      allow(Process).to receive(:uid).and_return(0)
      expect(described_class.for(posture(:balanced), proof: restricted).reason).to match(/run Reanimator as an ordinary user; reanimator --allow-unconfined/)
    end

    it "lets no permission override a posture or a contract that requires confinement" do
      secrets = Reanimator::Secrets.new(paths: ["~/.aws"])
      decisions = %i[strict local].map { |name| described_class.for(posture(name), allow_unconfined: true, proof: unproven) } +
        [described_class.for(posture(:balanced), secrets: secrets, allow_unconfined: true, proof: unproven)]

      expect(decisions).to all(be_refused)
      expect(decisions.map(&:reason)).to all(end_with("; --allow-unconfined does not change that"))
    end

    it "names what a container lacks, where that is what failed" do
      allow(Process).to receive(:uid).and_return(1000)
      ["unshare: unshare failed: Operation not permitted", "could not mount /proc for the check"].each do |failure|
        expect(described_class.remedy(failure)).to include("--security-opt seccomp=unconfined", "--security-opt systempaths=unconfined"), failure
      end
      expect(described_class.remedy("something else")).to be_nil
    end

    it "confines where it can whatever is permitted" do
      expect(described_class.for(posture(:balanced), allow_unconfined: true, proof: proven)).to be_confined
    end

    it "runs balanced and custom unconfined when that is permitted, and says what that means" do
      %i[balanced custom].each do |name|
        decision = described_class.for(posture(name), allow_unconfined: true, proof: unproven("no Linux namespaces on arm64-darwin"))

        expect(decision).not_to be_refused
        expect(decision).not_to be_confined
        expect(decision.reason).to eq("not confined (no Linux namespaces on arm64-darwin): checks ran as you, " \
          "able to read your home directory and Reanimator's own environment, write outside their copy, signal your " \
          "processes, and leave running a process that left their session or outlived a Reanimator killed outright")
      end
    end

    it "says plainly when unconfined checks ran as root" do
      allow(Process).to receive(:uid).and_return(0)
      decision = described_class.for(posture(:balanced), allow_unconfined: true, proof: unproven)

      expect(decision.reason).to include("checks ran as root with full capabilities, able to read and change anything " \
        "on this host")
    end

    it "requires confinement under any posture once the contract declares secret paths to hide" do
      secrets = Reanimator::Secrets.new(paths: ["~/.aws"])
      decision = described_class.for(posture(:balanced), secrets: secrets, proof: unproven)

      expect(decision).to be_refused
      expect(decision.reason).to include("contract's secrets (security.secrets) requires checks confined")
    end

    # Review of #33: an unconfined check can read Reanimator's own
    # environment (/proc/<ppid>/environ, `ps eww`), so dropping a name from
    # the check's environment hides nothing without confinement.
    it "requires it for secret environment names too, which an unconfined check could read from Reanimator" do
      secrets = Reanimator::Secrets.new(env: ["AWS_PROFILE"])
      decision = described_class.for(posture(:balanced), secrets: secrets, proof: unproven)

      expect(decision).to be_refused
      expect(decision.reason).to include("contract's secrets (security.secrets) requires checks confined")
    end

    it "asks the probe for the network setting the run will use" do
      asked = []
      described_class.for(posture(:strict), net: true, proof: ->(net) { asked << net and proven.call(net) })

      expect(asked).to eq([true])
    end
  end

  describe ".proof" do
    around do |example|
      described_class.instance_variable_set(:@proofs, nil)
      example.run
      described_class.instance_variable_set(:@proofs, nil)
    end

    # Linux alone, as on a Linux host, wherever the spec runs.
    before do
      stub_const("Reanimator::Confinement::BACKENDS", ->(_ruby = nil) { [Reanimator::Confinement::Linux] })
      allow(Reanimator::Confinement::Linux).to receive(:here?).and_return(true)
    end

    it "probes once per process and network setting, and trusts nothing it did not prove" do
      allow(Reanimator::Confinement::Linux).to receive(:unproven).and_return("the root filesystem was writable")

      2.times { expect(described_class.proof(false).failure).to eq("the root filesystem was writable") }
      described_class.proof(true)

      expect(Reanimator::Confinement::Linux).to have_received(:unproven).with(net: false).once
      expect(Reanimator::Confinement::Linux).to have_received(:unproven).with(net: true).once
    end

    it "names no backend at all when the probe fails" do
      allow(Reanimator::Confinement::Linux).to receive(:unproven).and_return("a background process outlived its check")

      expect(described_class.proof(false).backend).to be_nil
    end

    # ADR-010 decision 6: the Apple backend's image follows the floor, so
    # the floor is part of what was proven.
    it "probes again for another Ruby floor" do
      allow(Reanimator::Confinement::Linux).to receive(:unproven).and_return("x")
      described_class.proof(false, "3.3")
      described_class.proof(false, "3.4")
      described_class.proof(false, "3.3")

      expect(Reanimator::Confinement::Linux).to have_received(:unproven).twice
    end

    it "asks only the backends for this platform, so a Linux refusal does not name Apple container, or the reverse" do
      apple = Reanimator::Confinement::AppleContainer.new("3.3")
      stub_const("Reanimator::Confinement::BACKENDS", ->(_ruby = nil) { [Reanimator::Confinement::Linux, apple] })
      allow(apple).to receive(:here?).and_return(false)
      allow(apple).to receive(:unproven)
      allow(Reanimator::Confinement::Linux).to receive(:unproven).and_return("unprivileged user namespaces are unavailable")

      expect(described_class.proof(false).failure).to eq("unprivileged user namespaces are unavailable")
      expect(apple).not_to have_received(:unproven)
    end
  end

  describe Reanimator::Confinement::Linux do
    describe ".layout" do
      let(:home) { make_repo(files: {"toolchain/bin/ruby" => "", ".gem/credentials" => "token", ".aws/config" => "x"}) }
      let(:workspace) { make_repo }
      let(:env) { {"HOME" => home, "PATH" => "/usr/bin"} }

      def layout(secrets: Reanimator::Secrets.none, keep: [])
        described_class.layout(workspace: workspace, host: env, secrets: secrets, keep: keep)
      end

      it "binds back toolchain directories under home, and nothing beside them" do
        plan = layout(keep: [File.join(home, "toolchain"), File.join(home, "toolchain/bin"), "/usr/local"])

        expect(plan[:homes]).to include(File.realpath(home))
        expect(plan[:keep]).to eq([File.join(File.realpath(home), "toolchain")])
      end

      it "hides declared secrets, reading ~/ as home, and never keeps a toolchain inside one" do
        secrets = Reanimator::Secrets.new(paths: ["~/.aws", "/nonexistent/secret"])
        plan = layout(secrets: secrets, keep: [File.join(home, ".aws")])

        expect(plan[:hidden]).to include(File.join(File.realpath(home), ".aws"))
        expect(plan[:hidden]).not_to include("/nonexistent/secret")
        expect(plan[:keep]).to be_empty
      end

      # Review of #33: such a path was silently dropped while the Mode line
      # said secrets were hidden. It now stops the check, naming the path.
      it "refuses, rather than skips, a declared secret that holds the workspace" do
        parent = File.dirname(File.realpath(workspace))
        plan = layout(secrets: Reanimator::Secrets.new(paths: [parent]))
        script = described_class.script(plan, Reanimator::ResourceLimits.default)

        refusal = "fail #{Shellwords.escape("the declared secret #{parent} holds the check's workspace, so it cannot " \
          "be hidden without hiding the check")}"
        expect(plan[:covering]).to eq([parent])
        expect(script.index(refusal)).to be < script.index("mount -t proc")
      end

      # Review of #33: BUNDLE_PATH=~/.bundle kept ~/.bundle/config readable.
      it "masks credential files even inside a toolchain directory it keeps" do
        plan = described_class.layout(workspace: workspace, host: env.merge("BUNDLE_PATH" => File.join(home, ".bundle")),
          secrets: Reanimator::Secrets.none, keep: [File.join(home, ".gem"), File.join(home, ".bundle")])

        expect(plan[:hidden]).to include(File.join(File.realpath(home), ".gem/credentials"))
        real = File.realpath(home)
        expect(described_class.credential_files(env)).to include(
          File.join(real, ".gem/credentials"), File.join(real, ".local/share/gem/credentials"), File.join(real, ".netrc")
        )
      end

      # Review of the confinement follow-ups: the official ruby image sets
      # BUNDLE_APP_CONFIG=/usr/local/bundle, so `bundle config set --local
      # github.com x:token` lands outside home, where no mask reached it. The
      # same file holds `path`, which `bundle exec` needs, so it is replaced
      # by a copy with only the settings, never hidden whole.
      it "replaces every Bundler config file it can locate with one that holds no credentials" do
        app_config = make_repo(files: {"config" => %(BUNDLE_PATH: "/bundle"\nBUNDLE_GITHUB__COM: "x:APPTOKEN"\n)})
        user_config = make_repo(files: {"config" => %(BUNDLE_X__COM: "x:USERTOKEN"\n)})
        FileUtils.mkdir_p(File.join(home, ".bundle"))
        File.write(File.join(home, ".bundle/config"), %(BUNDLE_JOBS: "4"\nBUNDLE_H__COM: "x:HOMETOKEN"\n))
        gem_home = make_repo(files: {"config" => %(BUNDLE_G__COM: "x:GEMHOMETOKEN"\n)})
        host = env.merge("BUNDLE_APP_CONFIG" => app_config, "BUNDLE_USER_CONFIG" => File.join(user_config, "config"),
          "GEM_HOME" => gem_home)
        plan = described_class.layout(workspace: workspace, host: host, secrets: Reanimator::Secrets.none, keep: [])

        expect(plan[:filtered].to_h).to include(
          File.join(File.realpath(gem_home), "config") => "",
          File.join(File.realpath(app_config), "config") => %(BUNDLE_PATH: "/bundle"\n),
          File.join(File.realpath(user_config), "config") => "",
          File.join(File.realpath(home), ".bundle/config") => %(BUNDLE_JOBS: "4"\n)
        )
      end

      # Review of #36: Bundler reads a relative BUNDLE_APP_CONFIG, and a
      # relative BUNDLE_CONFIG, against where it runs; they were skipped.
      it "reads relative Bundler config locations against the directory Reanimator runs in" do
        here = make_repo(files: {"ci-bundle/config" => %(BUNDLE_A__COM: "x:RELTOKEN"\n), "user.yml" => %(BUNDLE_B__COM: "x:T"\n)})
        plan = Dir.chdir(here) do
          described_class.layout(workspace: workspace, host: env.merge("BUNDLE_APP_CONFIG" => "ci-bundle", "BUNDLE_CONFIG" => "user.yml"),
            secrets: Reanimator::Secrets.none, keep: [])
        end

        expect(plan[:filtered].to_h).to include(File.join(File.realpath(here), "ci-bundle/config") => "",
          File.join(File.realpath(here), "user.yml") => "")
      end

      # Review of #36: `bundle install` of a git source fetched with a
      # credential leaves a `url` with `user:token@` in the bare clone it
      # caches, under the install path or Bundler's user cache.
      it "shows the check each cached git source without the password in its URL" do
        git = "[remote \"origin\"]\n\turl = https://x:GITTOKEN@gems.example/foo.git\n\textraheader = AUTHORIZATION: basic GITTOKEN\n"  # trufflehog:ignore - fake credential fixture
        gems = make_repo(files: {"ruby/3.4.0/cache/bundler/git/foo-1/config" => git})
        cache = make_repo(files: {"git/bar-1/config" => git})
        app_config = make_repo(files: {"config" => %(BUNDLE_PATH: "#{gems}"\n)})
        plan = described_class.layout(workspace: workspace, host: env.merge("BUNDLE_APP_CONFIG" => app_config,
          "BUNDLE_USER_CACHE" => cache), secrets: Reanimator::Secrets.none, keep: [])

        expected = "[remote \"origin\"]\n\turl = https://gems.example/foo.git\n"
        expect(plan[:filtered].to_h).to include(File.join(File.realpath(gems), "ruby/3.4.0/cache/bundler/git/foo-1/config") => expected,
          File.join(File.realpath(cache), "git/bar-1/config") => expected)
      end

      # Review of #36, round 3: each of these is a place Bundler really
      # installs to or caches in, and was not looked in.
      it "finds cached git sources under a path the checkout names, a user home, and every Ruby of a version manager" do
        git = "[remote \"origin\"]\n\turl = https://x:GITTOKEN@gems.example/foo.git\n" # trufflehog:ignore - fake credential fixture
        outside = File.realpath(make_repo(files: {"ruby/3.4.0/cache/bundler/git/a-1/config" => git}))
        user_home = File.realpath(make_repo(files: {"cache/git/b-1/config" => git}))
        rbenv = File.realpath(make_repo(files: {"versions/3.3.0/lib/ruby/gems/3.3.0/cache/bundler/git/c-1/config" => git,
                                                "versions/3.3.0/etc/gemrc" => "x"}))
        asdf = File.realpath(make_repo(files: {"installs/ruby/3.2.0/lib/ruby/gems/3.2.0/cache/bundler/git/d-1/config" => git, "shims/ruby" => ""}))
        origin = make_repo(files: {".bundle/config" => "BUNDLE_PATH: #{outside}\n"}) # as Bundler 4 writes it
        plan = described_class.layout(workspace: workspace, secrets: Reanimator::Secrets.none, keep: [], origin: origin,
          host: env.merge("BUNDLE_USER_HOME" => user_home, "RBENV_ROOT" => rbenv, "PATH" => "#{asdf}/shims:/usr/bin"))

        found = plan[:filtered].to_h
        expect(found.values_at("#{outside}/ruby/3.4.0/cache/bundler/git/a-1/config", "#{user_home}/cache/git/b-1/config",
          "#{rbenv}/versions/3.3.0/lib/ruby/gems/3.3.0/cache/bundler/git/c-1/config",
          "#{asdf}/installs/ruby/3.2.0/lib/ruby/gems/3.2.0/cache/bundler/git/d-1/config"))
          .to all(eq("[remote \"origin\"]\n\turl = https://gems.example/foo.git\n"))
        expect(found["#{rbenv}/versions/3.3.0/etc/gemrc"]).to eq(described_class::EMPTY_GEMRC)
        expect(plan[:keep]).not_to include(outside)
      end

      # Review of #36, round 4.
      it "finds cached git sources under a relative path, and behind a linked vendor/bundle" do
        git = "[remote \"origin\"]\n\turl = https://x:GITTOKEN@gems.example/foo.git\n" # trufflehog:ignore - fake credential fixture
        top = File.realpath(make_repo(files: {"shared/ruby/3.4.0/cache/bundler/git/a-1/config" => git, "linked/ruby/3.4.0/cache/bundler/git/b-1/config" => git,
                                              "app/.bundle/config" => %(BUNDLE_PATH: "../shared"\n), "app/vendor/x" => "", "conf/config" => %(BUNDLE_PATH: "../shared"\n), "bare/x" => ""}))
        File.symlink("../../linked", File.join(top, "app/vendor/bundle"))
        filtered = ->(host, origin) { described_class.layout(workspace: workspace, secrets: Reanimator::Secrets.none, keep: [], origin: origin, host: host)[:filtered].to_h.keys }

        expect(filtered.call(env, "#{top}/app")).to include("#{top}/shared/ruby/3.4.0/cache/bundler/git/a-1/config",
          "#{top}/linked/ruby/3.4.0/cache/bundler/git/b-1/config")
        FileUtils.mkdir_p("#{top}/plain/vendor") # no config at all
        File.symlink("../../linked", "#{top}/plain/vendor/bundle")
        expect(filtered.call(env, "#{top}/plain")).to include("#{top}/linked/ruby/3.4.0/cache/bundler/git/b-1/config")
        expect(filtered.call(env.merge("BUNDLE_APP_CONFIG" => "#{top}/conf"), "#{top}/bare")).to include("#{top}/shared/ruby/3.4.0/cache/bundler/git/a-1/config")
      end

      # Review of #36, round 13: such a config read as one that names nothing.
      it "stops the check when a config cannot be searched for where Bundler installs" do
        top = File.realpath(make_repo(files: {"app/.bundle/config" => "# note\n" * 1001 + %( BUNDLE_PATH: "../gems"\n), "env/cache/bundler/git/b-1/config" => "[http]\n\textraheader = T\n",
                                              "gems/ruby/3.4.0/cache/bundler/git/a-1/config" => "[http]\n\textraheader = T\n"}))
        plan = -> { described_class.layout(workspace: workspace, host: env.merge("BUNDLE_PATH" => "../env"), secrets: Reanimator::Secrets.none, keep: [], origin: "#{top}/app") }
        script = -> { described_class.script(plan.call, Reanimator::ResourceLimits.default).delete("\\") }
        expect(plan.call[:filtered].to_h).to include("#{top}/gems/ruby/3.4.0/cache/bundler/git/a-1/config" => "[http]\n", "#{top}/env/cache/bundler/git/b-1/config" => "[http]\n")
        expect(script.call).not_to include("cannot be found")

        File.write("#{top}/app/.bundle/config", "#" * (Reanimator::BundlerConfig::MAX_SEARCHED + 1))
        expect(script.call).to include("the Bundler config #{top}/app/.bundle/config cannot be read").and include("cannot be found")
      end

      it "seals the user's runtime directory after the copy is placed in it" do
        run = File.realpath(make_repo(files: {"app/x" => ""}))
        allow(described_class).to receive(:runtime_dir).and_return(run)
        plan = ->(origin) { described_class.layout(workspace: workspace, host: env, secrets: Reanimator::Secrets.none, keep: [], origin: origin).values_at(:sealed, :around) }
        expect(plan.call("#{run}/app")).to eq([[], [run]])
        expect(plan.call(run)).to eq([[], []])
        expect(plan.call(File.realpath(make_repo))).to eq([[run], []])
      end

      it "filters the config of the repository around a checkout, and of the one a worktree was made from" do
        config = "[http]\n\textraheader = AUTHORIZATION: TOKEN\n"
        top = File.realpath(make_repo(files: {"mono/.git/config" => config, "mono/.git/HEAD" => "", "mono/.bundle/config" => %(BUNDLE_X__COM: "TOKEN"\n),
                                              "mono/packages/.bundle/config" => %(BUNDLE_X__COM: "TOKEN"\n), "mono/packages/a/x" => "",
                                              "mono/.git/worktrees/w/commondir" => "../..\n", "mono/.git/worktrees/w/config.worktree" => config}))
        FileUtils.mkdir_p("#{top}/w")
        File.write("#{top}/w/.git", "gitdir: #{top}/mono/.git/worktrees/w\n")
        filtered = ->(origin) { described_class.layout(workspace: workspace, secrets: Reanimator::Secrets.none, keep: [], origin: origin, host: env)[:filtered].to_h }

        expect(filtered.call("#{top}/mono/packages/a")).to include("#{top}/mono/.git/config" => "[http]\n", "#{top}/mono/.bundle/config" => "",
          "#{top}/mono/packages/.bundle/config" => "")
        expect(filtered.call("#{top}/w")).to include("#{top}/mono/.git/config" => "[http]\n", "#{top}/mono/.git/worktrees/w/config.worktree" => "[http]\n")
      end

      # Review of #36, round 5: a worktree made inside its main checkout, and
      # a submodule, stopped at their own .git.
      it "filters the configs of every repository around a nested worktree and a submodule" do
        config = "[http]\n\textraheader = AUTHORIZATION: TOKEN\n"
        top = File.realpath(make_repo(files: {".git/config" => config, ".git/worktrees/w/commondir" => "../..\n", ".git/modules/s/config" => config,
                                              ".bundle/config" => %(BUNDLE_X__COM: "TOKEN"\n), "trees/.bundle/config" => %(BUNDLE_X__COM: "TOKEN"\n),
                                              "trees/w/.git" => "gitdir: ../../.git/worktrees/w\n", "libs/s/.git" => "gitdir: ../../.git/modules/s\n"}))
        filtered = ->(origin) { described_class.layout(workspace: workspace, secrets: Reanimator::Secrets.none, keep: [], origin: origin, host: env)[:filtered].to_h }

        FileUtils.mkdir_p(["#{top}/.git/modules/a/modules/b", "#{top}/pkg"]) # siblings, seen from a package beside them
        ["#{top}/.git/modules/s", "#{top}/.git/modules/a/modules/b"].each { |dir| File.write("#{dir}/HEAD", "ref") }
        File.write("#{top}/.git/modules/a/modules/b/config", config)
        expect(filtered.call("#{top}/pkg")).to include("#{top}/.git/modules/s/config" => "[http]\n", "#{top}/.git/modules/a/modules/b/config" => "[http]\n")
        expect(filtered.call("#{top}/trees/w")).to include("#{top}/.git/config" => "[http]\n", "#{top}/.bundle/config" => "", "#{top}/trees/.bundle/config" => "")
        beside = make_repo(files: {".git" => "gitdir: #{top}/.git/worktrees/w\n"})
        expect(filtered.call(beside)).to include("#{top}/.git/config" => "[http]\n", "#{top}/.bundle/config" => "")
        expect(filtered.call("#{top}/libs/s")).to include("#{top}/.git/config" => "[http]\n", "#{top}/.git/modules/s/config" => "[http]\n", "#{top}/.bundle/config" => "")
      end

      it "reads relative XDG directories against the directory Reanimator runs in" do
        here = File.realpath(make_repo(files: {"d/gem/credentials" => "T", "c/gem/gemrc" => "T"}))
        plan = Dir.chdir(here) do
          described_class.layout(workspace: workspace, host: env.merge("XDG_DATA_HOME" => "d", "XDG_CONFIG_HOME" => "c"), secrets: Reanimator::Secrets.none, keep: [])
        end
        expect(plan[:hidden]).to include("#{here}/d/gem/credentials")
        expect(plan[:filtered].to_h).to include("#{here}/c/gem/gemrc" => described_class::EMPTY_GEMRC)
      end

      # Review of #36, round 12: the directory was bound back, being made
      # absolute, and the files in it not found, being looked for as written.
      it "masks the credentials in a toolchain directory named by a relative path" do
        here = File.realpath(make_repo(files: {"gems/credentials" => "T", "gems/config" => %(BUNDLE_X__COM: "T"\n), "rbenv/versions/3.3.0/etc/gemrc" => "T"}))
        plan = Dir.chdir(here) do
          described_class.layout(workspace: workspace, host: env.merge("GEM_HOME" => "gems", "RBENV_ROOT" => "rbenv"), secrets: Reanimator::Secrets.none, keep: [])
        end
        expect(plan[:hidden]).to include("#{here}/gems/credentials")
        expect(plan[:filtered].to_h).to include("#{here}/gems/config" => "", "#{here}/rbenv/versions/3.3.0/etc/gemrc" => described_class::EMPTY_GEMRC)
      end

      it "filters the git sources of Bundler's plugins where BUNDLE_USER_PLUGIN says" do
        plugins = File.realpath(make_repo(files: {"cache/bundler/git/p-1/config" => "[http]\n\textraheader = T\n"}))
        plan = described_class.layout(workspace: workspace, host: env.merge("BUNDLE_USER_PLUGIN" => plugins), secrets: Reanimator::Secrets.none, keep: [])
        expect(plan[:filtered].to_h).to include("#{plugins}/cache/bundler/git/p-1/config" => "[http]\n")
      end

      it "takes no directory for a credential file, and searches no home for the proof" do
        File.symlink("/tmp", File.join(home, ".netrc"))
        File.symlink("/tmp", File.join(home, ".gemrc"))
        FileUtils.mkdir_p("#{home}/.bundle")
        File.symlink("/usr", "#{home}/.bundle/config")
        masked = ->(host) { described_class.layout(workspace: workspace, host: host, secrets: Reanimator::Secrets.none, keep: []).then { |plan| plan[:hidden] + plan[:filtered].map(&:first) } }
        expect(masked.call(env)).not_to include(File.realpath("/tmp"), "/usr")

        [".netrc", ".gemrc", ".bundle/config"].each { |name| File.delete("#{home}/#{name}") && File.write("#{home}/#{name}", "x") }
        found = ->(host) { masked.call(host).grep(/\A#{Regexp.escape(File.realpath(home))}/).size }
        expect(found.call(env)).to be >= 3
        expect(found.call(env.merge(described_class::PROOF => "1"))).to eq(0)
      end

      it "seals only the outermost of the declared secrets around a checkout, in whatever order" do
        top = File.realpath(make_repo(files: {"a/b/app/x" => ""}))
        around = ->(*paths) { described_class.layout(workspace: workspace, host: env, secrets: Reanimator::Secrets.new(paths: paths), keep: [], origin: "#{top}/a/b/app")[:around] }
        expect(around.call("#{top}/a/b", "#{top}/a")).to eq(["#{top}/a"])
      end

      it "masks nothing located in the checkout, whose copy stands there, and any number of files elsewhere" do
        files = (1..500).to_h { |n| ["vendor/bundle/cache/bundler/git/g-#{n}/config", "\0"] }
        origin = File.realpath(make_repo(files: files))
        plan = described_class.layout(workspace: workspace, secrets: Reanimator::Secrets.none, keep: [], origin: origin,
          host: env.merge("BUNDLE_PATH" => "#{origin}/vendor/bundle", "GEMRC" => "#{origin}/rc"))
        expect(plan[:hidden] + plan[:filtered].map(&:first)).to all(satisfy { |path| !path.start_with?("#{origin}/") })

        beside = described_class.prefix(workspace: workspace, secrets: Reanimator::Secrets.none, limits: Reanimator::ResourceLimits.default, net: false,
          origin: make_repo, host: env.merge("BUNDLE_PATH" => "#{origin}/vendor/bundle"), filtered_dir: (staged = make_repo))
        expect(beside.map(&:bytesize).max).to be < described_class::MAX_SCRIPT / 2
        expect(File.readlines("#{staged}/before").grep(/\A-\t.*\/g-\d+\/config$/).size).to eq(500)
      end

      # Review of #36, round 7: a committed link under a directory the
      # user's GEM_HOME or PATH names chose what was bound back: ~/.ssh.
      it "binds back no toolchain directory the repository could have pointed elsewhere" do
        FileUtils.mkdir_p(%w[.ssh/shims tools/ruby work/mono/vendor/bundle].map { |dir| "#{home}/#{dir}" })
        real_home = File.realpath(home)
        mono = "#{real_home}/work/mono"
        origin = "#{mono}/pkg"
        FileUtils.mkdir_p(["#{mono}/.git", "#{origin}/.direnv", "#{origin}/gems"])
        {"#{origin}/.direnv/ruby" => "../../../../.ssh", "#{origin}/tools" => "#{real_home}/.ssh", "#{mono}/out" => "../../.ssh",
         "#{real_home}/mine" => "#{origin}/.direnv/ruby", "#{real_home}/alias" => "tools/ruby", "#{origin}/loop" => "loop"}.each { |link, target| File.symlink(target, link) }
        kept = ->(path) { described_class.layout(workspace: workspace, host: env, secrets: Reanimator::Secrets.none, origin: origin, keep: [path])[:keep] }

        %W[#{origin}/.direnv/ruby #{origin}/tools/shims #{origin}/gems #{mono}/out #{real_home}/mine #{origin}/loop].each { |path| expect(kept.call(path)).to eq([]), path }
        expect(kept.call("#{real_home}/tools/ruby")).to eq(["#{real_home}/tools/ruby"])
        expect(kept.call("#{real_home}/alias")).to eq(["#{real_home}/tools/ruby"]) # the user's own link
        expect(kept.call("#{mono}/vendor/bundle")).to eq(["#{mono}/vendor/bundle"])
      end

      # Review of #36, round 9: RubyGems had resolved GEM_HOME, and the
      # resolved path, ~/.ssh, no longer said that it came through the
      # checkout. This goes through the toolchain as a run does.
      it "binds back nothing a committed link leads to under any variable that names a toolchain" do
        real_home = File.realpath(home)
        FileUtils.mkdir_p(%w[.ssh/shims .gem/ruby work/app/.direnv].map { |dir| "#{real_home}/#{dir}" })
        origin = "#{real_home}/work/app"
        File.symlink("../../../.ssh", "#{origin}/.direnv/ruby")
        inside = "#{origin}/.direnv/ruby"
        kept = ->(host) { described_class.layout(workspace: workspace, host: host, secrets: Reanimator::Secrets.none, origin: origin, keep: described_class.toolchain(host))[:keep].grep(/\.ssh/) }
        here = env.except("GEM_HOME", "GEM_PATH")

        {"GEM_HOME" => inside, "GEM_PATH" => "/gems:#{inside}", "BUNDLE_PATH" => inside, "RBENV_ROOT" => inside, "RUBY_ROOT" => inside, "PATH" => "#{inside}/shims:/bin"}.each do |name, value|
          expect(kept.call(here.merge(name => value))).to be_empty, name
          relative = value.gsub("#{origin}/", "")
          stub_const("ENV", ENV.to_h.merge("GEM_HOME" => File.realpath(inside))) # as Bundler sets it, from the same variable
          Dir.chdir(origin) { expect(kept.call(here.merge(name => relative))).to be_empty, "relative #{name}" } unless name == "PATH"
          stub_const("ENV", ENV.to_h.except("GEM_HOME"))
        end
        # Review of round 11: the default path follows XDG_DATA_HOME and HOME.
        allow(Gem).to receive(:user_dir).and_return(inside)
        expect(kept.call(here)).to be_empty
        File.delete(inside)
        File.symlink("../../../.gem", inside)
        expect(described_class.toolchain(here)).to include(inside)
        allow(Gem).to receive(:user_dir).and_return("#{real_home}/.gem/ruby")
        expect(described_class.layout(workspace: workspace, host: here, secrets: Reanimator::Secrets.none, origin: origin, keep: described_class.toolchain(here))[:keep]).to include("#{real_home}/.gem/ruby")
      end

      it "binds back nothing another repository of the run, or a superproject, leads to" do
        real_home = File.realpath(home)
        FileUtils.mkdir_p(%w[.ssh up/.git up/gems down super/.git super/sub/.git].map { |dir| "#{real_home}/#{dir}" })
        %w[up super].each { |repo| File.symlink("../.ssh", "#{real_home}/#{repo}/link") }
        allow(Reanimator::Git).to receive(:distrusted).and_return([])
        Reanimator::Git.distrust("#{real_home}/up")
        kept = ->(origin, path) { described_class.layout(workspace: workspace, host: env, secrets: Reanimator::Secrets.none, origin: "#{real_home}/#{origin}", keep: ["#{real_home}/#{path}"])[:keep] }

        expect(kept.call("down", "up/link")).to eq([])
        expect(kept.call("super/sub", "super/link")).to eq([])
        expect(kept.call("down", "up/gems")).to eq(["#{real_home}/up/gems"]) # what is really there

        # Review of #36, round 14: a link that ended in the same repository
        # had all of it bound back, untracked files and .git too.
        File.symlink(".", "#{real_home}/up/all")
        File.symlink("..", "#{real_home}/super/up-one")
        expect(kept.call("down", "up/all")).to eq([])
        expect(kept.call("super/sub", "super/up-one")).to eq([])
        File.symlink("up", "#{real_home}/mine") # the user's own link to it
        Reanimator::Git.distrust("#{real_home}/mine")
        expect(kept.call("down", "mine/gems")).to eq(["#{real_home}/up/gems"])
      end

      it "searches a relative BUNDLE_PATH from every directory above that may hold the Gemfile" do
        top = File.realpath(make_repo(files: {".git/HEAD" => "", "packages/a/x" => "", "vendor/gems/ruby/3.4.0/cache/bundler/git/a-1/config" => "[http]\n\textraheader = T\n"}))
        plan = Dir.chdir("#{top}/packages/a") { described_class.layout(workspace: workspace, host: env.merge("BUNDLE_PATH" => "vendor/gems"), secrets: Reanimator::Secrets.none, keep: [], origin: Dir.pwd) }
        expect(plan[:filtered].to_h).to include("#{top}/vendor/gems/ruby/3.4.0/cache/bundler/git/a-1/config" => "[http]\n")
      end

      it "takes a distribution's gems in /usr/lib for no system file, and its programs and libraries for one" do
        allow(File).to receive(:executable?) { |path| path == "/usr/lib/x/tool" }
        expect(described_class.system?("/usr/lib/ruby/gems/3.4.0/cache/bundler/git/x-1/config")).to be(false)
        %w[/usr/lib/x/tool /usr/lib/libc.so /usr/lib/libc.so.6 /dev/null /proc/self/maps].each { |path| expect(described_class.system?(path)).to be(true), path }
      end

      it "reads names that are not in the locale's encoding, in a checkout whose name is not either" do
        origin = "#{File.realpath(make_repo)}/caf\u00e9"
        FileUtils.mkdir_p("#{origin}/\u00fc")
        File.symlink("/usr", "#{origin}/\u00fc/l\u00efnk")
        allow(Dir).to receive(:glob).and_wrap_original { |glob, *args, **options| glob.call(*args, **options).map { |path| path.dup.force_encoding(Encoding::US_ASCII) } }
        expect(described_class.links_out(origin)).to eq([File.realpath("/usr")])
      end

      it "says a link is worth putting back only where the check finds what it leads to" do
        real_home = File.realpath(home)
        FileUtils.mkdir_p(["#{real_home}/gems/shared", "#{real_home}/co"])
        reaches = ->(path) { described_class.reaches?(path, "#{real_home}/co", env.merge("GEM_HOME" => "#{real_home}/gems")) }
        ["/usr/bin/env", "/srv/shared", "#{real_home}/co/a", "#{real_home}/gems/shared"].each { |path| expect(reaches.call(path)).to be(true), path }
        [File.realpath("/tmp"), "#{File.realpath("/tmp")}/cov", "#{real_home}/scratch", real_home].each { |path| expect(reaches.call(path)).to be(false), path }
      end

      # Review of #36, round 11: such a link was put back, and dangled.
      it "takes a link for one a check can follow only where what it leads to is bound back" do
        real_home = File.realpath(home)
        FileUtils.mkdir_p(%w[.ssh co gems/private].map { |dir| "#{real_home}/#{dir}" })
        File.symlink("../.ssh", "#{real_home}/co/ruby")
        reaches = ->(path, gems, **options) { described_class.reaches?(path, "#{real_home}/co", env.merge("GEM_HOME" => gems), **options) }

        expect(reaches.call("#{real_home}/.ssh", "#{real_home}/co/ruby")).to be(false)
        host = env.merge("GEM_HOME" => "#{real_home}/co/ruby", "BUNDLE_PATH" => "#{real_home}/.ssh")
        expect(described_class.reaches?("#{real_home}/.ssh", "#{real_home}/co", host)).to be(false)
        secrets = Reanimator::Secrets.new(paths: ["~/gems/private", "/usr"])
        expect(reaches.call("#{real_home}/gems/private", "#{real_home}/gems", secrets: secrets)).to be(false)
        expect(reaches.call(File.realpath("/usr/bin/env"), "#{real_home}/gems", secrets: secrets)).to be(false)
        expect(reaches.call("#{real_home}/gems", "#{real_home}/gems", secrets: secrets)).to be(true)
      end

      it "makes nothing of the setup's where TMPDIR says" do
        allow(Dir).to receive(:tmpdir).and_return("/repository/tmp")
        expect(described_class.temporary_directory).to eq("/tmp")
        expect(File.realpath(described_class.stage({filtered: [], hidden: [], place: "/co"}, nil))).to start_with(File.realpath("/tmp"))
      end

      it "stops the check when the checkout holds the workspace, or what the setup needs" do
        stop = ->(origin) do
          described_class.prefix(workspace: workspace, host: env, secrets: Reanimator::Secrets.none, limits: Reanimator::ResourceLimits.default,
            net: false, origin: origin, filtered_dir: make_repo)[-2].delete("\\")
        end
        expect(stop.call(File.dirname(File.realpath(workspace)))).to include("holds the check's workspace; checks run in a disposable copy")
        expect(stop.call("/usr")).to match(/the checkout \/usr holds .*so the copy cannot take its place/)
      end

      it "lists what is masked in files, whatever a path holds, so the setup stays short" do
        odd = "/a\tb\nc\\d caf\xE9 $(x)'"
        dir = make_repo
        described_class.stage({filtered: [[odd, "x"], ["/co/in", "y"]], hidden: ["/h", "/co/s"], place: "/co"}, dir)
        expect(File.readlines("#{dir}/before", chomp: true).last).to eq("-\t/h")
        expect(File.read("#{dir}/inside")).to eq("1\t/co/in\n-\t/co/s\n")
        read = IO.popen(["/bin/sh", "-c", %q(tab=$(printf '\\t'); IFS=$tab read -r n f < "$1"; f=$(printf '%b.' "$f"); printf '%s' "${f%.}"), "sh", "#{dir}/before"], &:read)
        expect(read.b).to eq(odd.b)

        secrets = Reanimator::Secrets.new(paths: (1..2000).map { |n| File.join(workspace, "secret-#{n}\t#{"x" * 60}") }.each { |path| File.write(path, "") })
        argv = described_class.prefix(workspace: workspace, host: env, secrets: secrets, limits: Reanimator::ResourceLimits.default, net: false)
        expect(argv[-2].bytesize).to be < 16 * 1024
      end

      it "stops the check, saying why, should its setup still not fit in one argument" do
        script = described_class.bounded("x" * (described_class::MAX_SCRIPT + 1), "n0nce")
        expect(script.bytesize).to be < 16 * 1024
        expect(script.delete("\\")).to include("more than the 122880 one argument can hold")
      end

      # Review of #36, round 8: a config linked to /usr/bin/mount was masked,
      # and the setup could not go on.
      it "takes no system program or library for a credential file" do
        links = make_repo
        File.symlink("/bin/sh", "#{links}/rc")
        File.symlink(File.realpath("/usr/bin/env"), "#{links}/config")
        plan = described_class.layout(workspace: workspace, secrets: Reanimator::Secrets.none, keep: [],
          host: env.merge("GEMRC" => "#{links}/rc", "BUNDLE_APP_CONFIG" => links))
        expect(plan[:filtered].map(&:first) + plan[:hidden]).not_to include(File.realpath("/bin/sh"), File.realpath("/usr/bin/env"))
      end

      it "finds configs and repositories behind a directory the checkout links to" do
        git = "[remote \"o\"]\n\turl = https://x:GITTOKEN@h/foo.git\n" # trufflehog:ignore - fake credential fixture
        outside = File.realpath(make_repo(files: {"bundle/config" => %(BUNDLE_X__COM: "T"\n), "cache/foo-1/config" => git, "cache/foo-1/HEAD" => "ref", "cache/other/config" => "mine",
                                                  "gems/ruby/3.4.0/cache/bundler/git/a-1/config" => git, "clone/config" => git, "clone/HEAD" => "ref",
                                                  "engine/.bundle/config" => %(BUNDLE_X__COM: "T"\n), "noted/config" => %(# ours\nBUNDLE_X__COM: "T"\n),
                                                  "vendor/cache/g-1/config" => git, "vendor/cache/g-1/HEAD" => "ref", "vendor/bundle/ruby/3.4.0/cache/bundler/git/b-1/config" => git,
                                                  "projects/foo/vendor/bundle/ruby/3.4.0/cache/bundler/git/c-1/config" => git, "projects/foo/.bundle/config" => %(BUNDLE_X__COM: "T"\n)}))
        origin = File.realpath(make_repo(files: {"engines/a/vendor/x" => "", "vendor/x" => "", "sub/x" => ""}))
        {".bundle" => "bundle", "vendor/cache" => "cache", "engines/a/vendor/bundle" => "gems", "vendor/clone" => "clone",
         "engines/b" => "engine", "sub/.bundle" => "noted", "sub/vendor" => "vendor", "all" => "projects"}.each { |link, target| File.symlink("#{outside}/#{target}", "#{origin}/#{link}") }
        plan = described_class.layout(workspace: workspace, host: env, secrets: Reanimator::Secrets.none, keep: [], origin: origin)[:filtered].to_h

        clean = "[remote \"o\"]\n\turl = https://h/foo.git\n"
        expect(plan).to include("#{outside}/bundle/config" => "", "#{outside}/cache/foo-1/config" => clean, "#{outside}/clone/config" => clean,
          "#{outside}/engine/.bundle/config" => "", "#{outside}/noted/config" => "",
          "#{outside}/vendor/cache/g-1/config" => clean, "#{outside}/vendor/bundle/ruby/3.4.0/cache/bundler/git/b-1/config" => clean,
          "#{outside}/projects/foo/vendor/bundle/ruby/3.4.0/cache/bundler/git/c-1/config" => clean, "#{outside}/projects/foo/.bundle/config" => "",
          "#{outside}/gems/ruby/3.4.0/cache/bundler/git/a-1/config" => clean)
        expect(plan).not_to include("#{outside}/cache/other/config")
      end

      it "looks for gems where this process does too, but not to plan the proof" do
        stub_const("ENV", ENV.to_h.merge("GEM_HOME" => "/repository/vendor/bundle", "GEM_PATH" => "/repository/gems"))
        allow(Gem).to receive(:user_dir).and_return("/repository/.data/gem")
        expect(described_class.gem_path({"GEM_PATH" => "/a:/b"})).to include("/a", "/b", "/repository/vendor/bundle", "/repository/gems", "/repository/.data/gem", Gem.default_dir)
        expect(described_class.gem_path({described_class::PROOF => "1"})).to eq([Gem.default_dir])
        gems = make_repo # and never resolves one
        File.symlink("/usr", "#{gems}/link")
        found = described_class.gem_path({"GEM_HOME" => "#{gems}/link"})
        expect(found).to include("#{gems}/link")
        expect(found).not_to include("/usr")
      end

      it "looks for the gemrc a distribution's Ruby reads" do
        allow(described_class).to receive(:real) { |path| path }
        expect(described_class.gemrc_files(env)).to include("/etc/gemrc")
      end

      # Review of #36: RubyGems keeps credentials and source URLs where its
      # own environment says, not only under home.
      it "hides RubyGems' credentials and empties its config files wherever RubyGems would read them" do
        data = make_repo(files: {"gem/credentials" => ":rubygems_api_key: XDGTOKEN\n"})
        config = make_repo(files: {"gem/gemrc" => ":sources: [https://u:CFGTOKEN@gems.example/]\n", "custom" => "x"})  # trufflehog:ignore - fake credential fixture
        File.write(File.join(home, ".gemrc"), ":sources: [https://u:HOMETOKEN@gems.example/]\n")  # trufflehog:ignore - fake credential fixture
        plan = described_class.layout(workspace: workspace, host: env.merge("XDG_DATA_HOME" => data, "XDG_CONFIG_HOME" => config,
          "GEMRC" => File.join(config, "custom")), secrets: Reanimator::Secrets.none, keep: [])

        expect(plan[:hidden]).to include(File.join(File.realpath(data), "gem/credentials"))
        expect(plan[:filtered].to_h).to include(File.join(File.realpath(config), "gem/gemrc") => described_class::EMPTY_GEMRC,
          File.join(File.realpath(config), "custom") => described_class::EMPTY_GEMRC,
          File.join(File.realpath(home), ".gemrc") => described_class::EMPTY_GEMRC)
      end

      # Review of #36: kept lines went into the one `sh -c` argument, and
      # enough of them ran past MAX_ARG_STRLEN ("Argument list too long").
      it "writes the filtered copies to a directory of their own, never into the setup's argument" do
        configs = make_repo(files: (1..400).to_h { |n| ["c#{n}", %(BUNDLE_PATH: "/bundle/#{"x" * 300}"\n)] })
        dir = make_repo
        host = env.merge("GEMRC" => (1..400).map { |n| File.join(configs, "c#{n}") }.join(":"))
        argv = described_class.prefix(workspace: workspace, host: host, secrets: Reanimator::Secrets.none,
          limits: Reanimator::ResourceLimits.default, net: false, filtered_dir: dir)

        expect(argv[-2].bytesize).to be < 64 * 1024
        manifest = File.readlines(File.join(dir, "before"), chomp: true).to_h { |line| line.split("\t").reverse }
        expect(manifest.size).to be >= 400
        expect(File.read(File.join(dir, manifest.fetch(File.join(File.realpath(configs), "c1"))))).to eq(described_class::EMPTY_GEMRC)
      end

      it "leaves a located config's path into the checkout as it is, since the copy stands there" do
        origin = make_repo
        app_config = make_repo(files: {"config" => %(BUNDLE_PATH: "#{File.realpath(origin)}/vendor/bundle"\n)})
        plan = described_class.layout(workspace: workspace, host: env.merge("BUNDLE_APP_CONFIG" => app_config),
          secrets: Reanimator::Secrets.none, keep: [], origin: origin)

        expect(plan[:filtered].to_h.fetch(File.join(File.realpath(app_config), "config")))
          .to eq(%(BUNDLE_PATH: "#{File.realpath(origin)}/vendor/bundle"\n))
      end

      it "hides whole a Bundler config file it cannot read, since it cannot tell what to keep" do
        app_config = make_repo(files: {"config" => %(BUNDLE_GITHUB__COM: "x:APPTOKEN"\n)})
        allow(File).to receive(:read).and_call_original
        allow(File).to receive(:read).with(File.join(File.realpath(app_config), "config"), any_args).and_raise(Errno::EACCES)
        plan = described_class.layout(workspace: workspace, host: env.merge("BUNDLE_APP_CONFIG" => app_config),
          secrets: Reanimator::Secrets.none, keep: [])

        expect(plan[:filtered].to_h).not_to include(File.join(File.realpath(app_config), "config"))
        expect(plan[:hidden]).to include(File.join(File.realpath(app_config), "config"))
      end

      # Review of #33, round 2: the layout read $HOME from the check's
      # environment, which a contract can thin out, so `secrets.env: [HOME]`
      # switched the home mask off. It reads Reanimator's own environment.
      it "masks the home Reanimator runs with, whatever the contract drops from the check's environment" do
        thinned = Reanimator::CheckEnvironment.for(env.merge("GEM_HOME" => File.join(home, ".gem")), drop: %w[HOME GEM_HOME])
        expect(thinned).not_to include("HOME")

        plan = described_class.layout(workspace: workspace, host: env, secrets: Reanimator::Secrets.none, keep: [])
        expect(plan[:homes]).to include(File.realpath(home))
        expect(plan[:hidden]).to include(File.join(File.realpath(home), ".gem/credentials"))
      end

      it "masks the common sockets a read-only mount would still let a check connect to" do
        expect(described_class::SOCKETS).to include("/run/docker.sock", "/run/dbus/system_bus_socket", "/run/containerd/containerd.sock")
      end

      it "masks /tmp and /var/tmp, never the whole root as home" do
        plan = described_class.layout(workspace: workspace, host: {"HOME" => "/"}, secrets: Reanimator::Secrets.none, keep: [])

        expect(plan[:scratch]).to include("/tmp")
        expect(plan[:homes]).not_to include("/")
      end
    end

    describe ".toolchain" do
      it "keeps the running Ruby and its gem directories, and a version manager's root behind its shims" do
        paths = described_class.toolchain({"PATH" => "/home/u/.rbenv/shims:/usr/bin", "GEM_HOME" => "/home/u/.gem/ruby/3.4.0"})

        expect(paths).to include(RbConfig::CONFIG["prefix"], *Gem.path, "/home/u/.gem/ruby/3.4.0", "/home/u/.rbenv")
        expect(paths).not_to include("/home/u/.gem", "/home/u/.rbenv/shims")
      end

      # Review of #33, round 3: every PATH directory under home was bound
      # back, so PATH=$HOME/bin exposed ~/bin/deploy-token.
      it "keeps no other PATH directory" do
        paths = described_class.toolchain({"PATH" => "/home/u/bin:/home/u/.local/bin:/home/u/.rbenv/shims"})

        expect(paths).not_to include("/home/u/bin", "/home/u/.local/bin")
      end
    end

    # Review of #33, round 3: with HOME unset, or naming no directory, no
    # home was masked while the report said home was hidden.
    describe ".homes" do
      let(:passwd) { make_repo }

      before { allow(Etc).to receive(:getpwuid).and_return(Struct.new(:dir).new(passwd)) }

      it "is the account's home when HOME is unset or names no directory" do
        expect(described_class.homes({})).to eq([File.realpath(passwd)])
        expect(described_class.homes({"HOME" => "/nonexistent"})).to eq([File.realpath(passwd)])
      end

      it "is both when HOME and the account's home differ" do
        other = make_repo
        expect(described_class.homes({"HOME" => other})).to contain_exactly(File.realpath(other), File.realpath(passwd))
      end

      it "stops the check when no home can be identified at all" do
        allow(Etc).to receive(:getpwuid).and_return(nil)
        plan = described_class.layout(workspace: make_repo, host: {}, secrets: Reanimator::Secrets.none, keep: [])

        expect(plan[:homes]).to be_empty
        expect(described_class.script(plan, Reanimator::ResourceLimits.default))
          .to include("no home directory could be identified to hide")
      end
    end

    # Review of #33, round 3: a declared secret over something the setup
    # needs failed later with a misleading message ("prlimit is not
    # installed" for /dev/null, "could not mask /dev/shm" for /usr).
    describe "a declared secret the setup itself needs" do
      it "stops the check, naming the secret and what it would take away" do
        %w[/dev/null /usr].each do |secret|
          plan = described_class.layout(workspace: make_repo, host: {"HOME" => make_repo}, secrets: Reanimator::Secrets.new(paths: [secret]), keep: [])
          script = described_class.script(plan, Reanimator::ResourceLimits.default).gsub("\\ ", " ")

          expect(script).to match(/declared secret #{Regexp.escape(secret)}\\? holds .*which confinement itself needs/)
        end
      end
    end

    describe ".script" do
      it "drops to the invoking user in a second namespace, so the masks it made are locked" do
        layout = {workspace: "/w", place: "/co", scratch: ["/tmp"], homes: ["/home/u"], keep: [], sealed: [], hidden: [], covering: [], around: [], needed: [],
                  staged: "/f"}
        script = described_class.script(layout, Reanimator::ResourceLimits.default, nonce: "n0nce")

        expect(script).to match(%r{PATH=\$check_path exec /\S+/prlimit --nproc=512:512 /\S+/unshare --user --mount --map-user=#{Process.uid} --map-group=#{Process.gid} -- /\S+/sh -c})
        expect(script).to end_with("3<<'REANIMATOR_STARTED'\nreanimator-confinement[n0nce]: started\nREANIMATOR_STARTED")
        expect(script).to include("mount -t proc proc /proc")
      end

      # Review of #33: one tmpfs per scratch mount gave each its own
      # memory_mb; they now share one budget.
      it "gives /tmp, /var/tmp, /dev/shm and home one shared scratch budget" do
        layout = {workspace: "/w", scratch: ["/tmp", "/var/tmp"], homes: ["/home/u"], keep: [], sealed: [], hidden: [], covering: [], needed: []}
        script = described_class.script(layout, Reanimator::ResourceLimits.new(memory_mb: 300))

        expect(script.scan(/mount -t tmpfs -o [^ ]*size=300m/).size).to eq(1)
        expect(script).to include("mount --bind /dev/shm/scratch/tmp /tmp").and include("mount --bind /dev/shm/scratch/home /home/u")
      end

      # Found on GitHub's runners: inside a confined check, /dev holds no
      # /dev/disk, so a remount that looked "/" up in /etc/fstab
      # ("UUID=...") failed, and confinement nested in a check broke.
      it "never lets mount consult /etc/fstab for a remount" do
        layout = {workspace: "/w", scratch: ["/tmp"], homes: ["/h"], keep: ["/h/k"], sealed: [], hidden: ["/s"], covering: [], needed: []}
        script = described_class.script(layout, Reanimator::ResourceLimits.default)

        expect(script.scan(/mount (?:--options-source disable )?-o "?remount/).size).to be >= 3
        expect(script.scan(/mount -o "?remount/)).to be_empty
      end

      it "gives the check terminals of its own" do
        layout = {workspace: "/w", scratch: [], homes: ["/h"], keep: [], sealed: [], hidden: [], covering: [], needed: []}

        expect(described_class.script(layout, Reanimator::ResourceLimits.default)).to include("mount -t devpts -o newinstance")
      end

      # Review of #33, round 3: dash exec'd a single-program check as PID 1
      # of its namespace, where signals with default disposition are
      # dropped, so SIGXCPU never ended a CPU-bound check.
      it "never runs the check as PID 1: a shell waits for it" do
        layout = {workspace: "/w", scratch: [], homes: ["/h"], keep: [], sealed: [], hidden: [], covering: [], needed: []}

        expect(described_class.script(layout, Reanimator::ResourceLimits.default)).to include(%("$@"; exit $?))
      end
    end
  end

  # Needs a host with unprivileged user namespaces that allow mounts.
  # Elsewhere it shows as pending, so a green run never hides that
  # confinement went untested. Where they exist, the probe must pass: a
  # property it cannot prove fails here rather than pending.
  def namespaces?
    RUBY_PLATFORM.include?("linux") &&
      system("unshare", "--user", "--map-root-user", "--mount", "true", out: File::NULL, err: File::NULL)
  end

  # Review of #33: as root, the inner namespace kept the check root with
  # every capability, and the kernel exempts root from the process limit,
  # while the probe only read the limit. Run as root to see it refused.
  describe "real confinement, attempted as root" do
    before { skip "needs root on Linux with namespaces" unless Process.uid.zero? && namespaces? }

    it "is never proven, and says how to get it" do
      expect(described_class::Linux.unproven(net: false))
        .to match(/process limit|capabilities/).and include("Reanimator is running as root")
    end
  end

  # Review of #33, round 4: the probe's own refusals had nothing pinning
  # them. Each spec breaks one property on purpose and expects the probe to
  # refuse.
  describe "the probe, against confinement broken on purpose" do
    before { skip "needs Linux namespaces as an ordinary user" unless namespaces? && !Process.uid.zero? }

    # The real backend, with its setup script edited.
    def broken(&edit)
      Module.new do
        define_singleton_method(:prefix) do |**plan|
          argv = Reanimator::Confinement::Linux.prefix(**plan)
          index = argv.index("-c") + 1
          argv[index] = edit.call(argv[index])
          argv
        end
      end
    end

    def failure_of(backend) = Reanimator::Confinement::Linux::Probe.new(backend, net: false).failure

    # Review of #36, round 3: the probe ran `grep`, `ls` and `sh` from the
    # check's PATH, where the repository can put its own.
    # What it runs with is read here, since a planted program would have to
    # stand somewhere confinement leaves visible, which differs by host.
    it "asks only the system's programs, whatever PATH and RUBYLIB hold" do
      base = Reanimator::CheckEnvironment.base.merge("PATH" => "/repository/bin:#{ENV["PATH"]}", "RUBYOPT" => "-W0", "RUBYLIB" => "/repository/lib")
      allow(Reanimator::CheckEnvironment).to receive(:base).and_return(base)
      given = []
      allow(Reanimator::BoundedCommand).to receive(:run).and_wrap_original do |run, command, **options|
        given << options[:env]
        run.call(command, **options)
      end

      expect(failure_of(Reanimator::Confinement::Linux)).to be_nil
      expect(given.size).to eq(2)
      expect(given).to all(include("PATH" => Reanimator::SystemTools.search_path))
      expect(given.flat_map(&:keys)).not_to include("RUBYOPT", "RUBYLIB")
    end

    # Review of #36, round 8: a variable that names a place in the checkout
    # let committed files make the proof fail, and `balanced` ran unconfined.
    it "is not changed by anything a repository can put under the variables a run is planned from" do
      repo = make_repo(files: (1..300).to_h { |n| ["gems/cache/bundler/git/r\n#{"x" * 200}#{n}/config", "\0"] }
        .merge((1..1500).to_h { |n| ["rbenv/versions/v#{n}/etc/gemrc", "x"] }))
      FileUtils.mkdir_p(["#{repo}/.bundle", "#{repo}/home", "#{repo}/gems/cache/bundler/git/x"])
      ["#{repo}/.bundle/config", "#{repo}/rc", "#{repo}/gems/cache/bundler/git/x/config", "#{repo}/home/.gemrc", "#{repo}/home/.netrc"].each { |link| File.symlink("/usr/bin/mount", link) }
      allow(Reanimator::CheckEnvironment).to receive(:base).and_return(Reanimator::CheckEnvironment.base.merge("BUNDLE_APP_CONFIG" => "#{repo}/.bundle",
        "GEM_HOME" => "#{repo}/gems", "GEM_PATH" => "#{repo}/gems", "BUNDLE_PATH" => "#{repo}/gems", "GEMRC" => "#{repo}/rc", "RBENV_ROOT" => "#{repo}/rbenv", "HOME" => "#{repo}/home"))
      # What this process's own environment leads RubyGems to, whatever the
      # probe is given (round 11): a file in home, which cannot be bound back.
      # A confined run of this suite has an empty home, and nothing to link to.
      account = Reanimator::Confinement::Linux.homes({}).first
      file = Dir.children(account).sort.map { |name| File.join(account, name) }.find { |path| File.file?(path) }
      File.symlink(file, "#{repo}/user-gems") if file
      allow(Gem).to receive(:user_dir).and_return("#{repo}/user-gems")
      File.symlink("/dev/shm", "#{repo}/tmp")
      allow(Dir).to receive(:tmpdir).and_return("#{repo}/tmp")
      planned = []
      watched = broken { |script| script }
      watched.define_singleton_method(:prefix) { |**plan| Reanimator::Confinement::Linux.prefix(**plan).tap { planned << plan[:host] } }

      expect(failure_of(watched)).to be_nil
      expect(planned.size).to eq(2)
      expect(planned.map(&:values).flatten.grep(/\A#{Regexp.escape(repo)}/)).to be_empty
      expect(planned).to all(include(Reanimator::Confinement::Linux::PROOF))
    end

    # Review of #36, round 12: files in home may be links into a repository
    # of dotfiles, or home may be the checkout.
    it "is not changed by where the files in the account's home lead" do
      home = File.realpath(make_repo(files: {"other" => ""}))
      FileUtils.mkdir_p("#{home}/.bundle")
      {".gemrc" => "/usr/bin/mount", ".netrc" => "/tmp", ".bundle/config" => RbConfig.ruby}.each { |link, target| File.symlink(target, "#{home}/#{link}") }
      allow(Reanimator::Confinement::Linux).to receive(:homes).and_return([home])
      expect(failure_of(Reanimator::Confinement::Linux)).to be_nil
    end

    it "is proven with more cached git sources than one argument holds" do
      cache = make_repo(files: (1..600).to_h { |n| ["git/#{"long-name-" * 20}#{n}/config", "[core]\n"] })
      allow(Reanimator::CheckEnvironment).to receive(:base)
        .and_return(Reanimator::CheckEnvironment.base.merge("GEM_HOME" => File.join(cache, "none"), "BUNDLE_PATH" => cache))

      expect(failure_of(Reanimator::Confinement::Linux)).to be_nil
    end

    it "refuses when /dev holds a device it should not" do
      extra = broken do |script|
        script.sub("mount --options-source disable -o remount,bind,ro,nosuid /dev/shm/dev",
          "touch /dev/shm/dev/extra-disk && mount --bind /dev/zero /dev/shm/dev/extra-disk && " \
          "mount --options-source disable -o remount,bind,ro,nosuid /dev/shm/dev")
      end

      expect(failure_of(extra)).to eq("the device /dev/extra-disk was visible")
    end

    it "refuses when a home is left unmasked" do
      homes = Reanimator::Confinement::Linux.homes(Reanimator::CheckEnvironment.base)
      masked_already = File.readlines("/proc/self/mountinfo").any? do |line|
        homes.include?(line.split[4]) && line.split(" - ").last.start_with?("tmpfs ")
      end
      skip "home is already a tmpfs here (inside a confined check)" if masked_already

      unmasked = broken { |script| script.gsub(%r{^mkdir -p \S+ && mount --bind /dev/shm/scratch/home .*$}, ":") }

      expect(failure_of(unmasked)).to match(/\Athe home directory \S+ was not masked\z/)
    end

    it "refuses when a file Reanimator's environment names shows the check its credential" do
      unfiltered = broken { |script| script.sub("mask_all() {", "mask_all() { return 0;") }

      expect(failure_of(unfiltered)).to match(%r{\Athe credential (in \./(user-config|user-cache/git/probe-0/config|gemrc) reached the check|file .*/data/gem/credentials was readable)\z})
    end

    it "refuses when the copy is not put in the checkout's place" do
      apart = broken { |script| script.sub(%r{^mkdir -p (\S+/checkout) && mount --move /dev/shm/0 \S+ \|\|}) { "mkdir -p #{$1}-other && mount --move /dev/shm/0 #{$1}-other && mkdir -p #{$1} ||" } }
      expect(failure_of(apart)).to eq("the copy was not in the checkout's place")

      shown = broken { |script| script.sub(%r{^(cd (\S+/checkout) \|\|)}) { ": > #{$2}/original; #{$1}" } }
      expect(failure_of(shown)).to eq("the checkout the workspace was copied from was visible")

      copied = broken { |script| script.sub(%r{^mkdir -p (\S+/checkout) && mount --move /dev/shm/0 \S+ \|\|}) { "mkdir -p #{$1} && cp -r /dev/shm/0/. #{$1} ||" } }
      expect(failure_of(copied)).to eq("nothing was mounted at the checkout's path")

      elsewhere = broken { |script| script.sub(%r{^cd \S+/checkout \|\|}, "cd / ||") }
      expect(failure_of(elsewhere)).to eq("the check did not run at the checkout's path")
    end

    it "refuses when a Bundler config file loses the settings bundle exec needs" do
      emptied = broken { |script| script.sub('mount --bind /dev/shm/filtered/"$n" "$f"', 'mount --bind /dev/null "$f"') }

      expect(failure_of(emptied)).to eq("the Bundler config file user-config lost its settings, which bundle exec needs")
    end

    it "refuses when the copy kept a credential Bundler wrote there" do
      allow(Reanimator::Isolation).to receive(:filter_bundler_files)

      expect(failure_of(Reanimator::Confinement::Linux)).to match(/\Athe credential in \S+ reached the check\z/)
    end
  end

  it "refuses confinement where the kernel cannot be asked to end a check with Reanimator" do
    allow(Reanimator::ParentDeath).to receive(:number).and_return(nil)

    expect(Reanimator::Confinement::Linux::Probe.new(Reanimator::Confinement::Linux, net: false).failure)
      .to include("cannot be asked to end a check with Reanimator")
  end

  describe Reanimator::ParentDeath do
    it "ends a child whose parent is already gone by the time it asks" do
      skip "no prctl here" unless described_class.number

      pid = Process.fork do
        described_class.kill_me_with(Process.ppid + 1_000_000)
        exit!(0)
      end
      Process.wait(pid)

      expect($?.termsig).to eq(9)
    end
  end

  describe "real confinement" do
    before do
      skip "no unprivileged mount namespaces on #{RUBY_PLATFORM}" unless namespaces?
      skip "running as root, where confinement is refused by design" if Process.uid.zero?
    end

    let(:home) { make_repo(files: {"credentials" => "token"}) }
    let(:workspace) { make_repo(files: {"secret.key" => "token"}) }
    let(:secrets) { Reanimator::Secrets.new(paths: [File.join(workspace, "secret.key")], env: ["CI"]) }

    def confined(command, net: false)
      env = Reanimator::CheckEnvironment.for(Reanimator::CheckEnvironment.base.merge("HOME" => home,
        "REANIMATOR_GITHUB_TOKEN" => "token", "CI" => "true"), drop: secrets.env)
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: env, secrets: secrets,
        limits: Reanimator::ResourceLimits.default, net: net)
      Reanimator::BoundedCommand.run(command, chdir: workspace, timeout: 20, env: env, prefix: prefix,
        rlimits: Reanimator::ResourceLimits.default.spawn_options)
    end

    # Review of #34: a committed bin/unshare on a relative PATH entry ran on
    # the host, before anything was proven, and could fake the probe.
    it "never runs a confinement tool the repository holds, whatever PATH says" do
      planted = File.join(Dir.tmpdir, "reanimator-planted-#{Process.pid}")
      repo = make_repo(files: %w[unshare prlimit mount sh].to_h { |tool| ["bin/#{tool}", "#!/bin/sh\necho #{tool} >> #{planted}\n"] })
      Dir.glob(File.join(repo, "bin/*")).each { |tool| File.chmod(0o755, tool) }
      saved = ENV["PATH"]
      proven = Dir.chdir(repo) do
        ENV["PATH"] = "bin:.:#{saved}"
        described_class::Linux.unproven(net: true)
      ensure
        ENV["PATH"] = saved
      end
      argv = described_class::Linux.prefix(workspace: workspace, secrets: Reanimator::Secrets.none,
        limits: Reanimator::ResourceLimits.default, net: false)

      expect(proven).to be_nil
      expect(File.exist?(planted)).to be(false)
      expect(argv.first).to eq(Reanimator::SystemTools.path("unshare"))
      expect(argv[-4]).to eq(Reanimator::SystemTools.path("sh"))
      expect(argv[-2]).to start_with("check_path=$PATH\nPATH=")
    ensure
      FileUtils.rm_f(planted) if planted
    end

    it "is not proven without a tool in a system directory, and says which" do
      allow(Reanimator::SystemTools).to receive(:path).and_call_original
      allow(Reanimator::SystemTools).to receive(:path).with("prlimit").and_return(nil)
      expect(described_class::Linux.unproven(net: false)).to start_with("prlimit not found in a root-owned system directory")
    end

    it "proves every property before it is trusted" do
      expect(described_class::Linux.unproven(net: false)).to be_nil
      expect(described_class::Linux.unproven(net: true)).to be_nil
    end

    it "lets a check write its workspace and nothing it can reach outside it" do
      outside = make_repo
      result = confined("touch inside && touch #{outside}/escaped; touch $HOME/planted; touch /etc/planted; echo done")

      expect(result.output).to include("done")
      expect(File.exist?(File.join(workspace, "inside"))).to be(true)
      expect(Dir.children(outside)).to be_empty
      expect(Dir.children(home)).to eq(["credentials"])
    end

    it "hides home, declared secrets and variables outside the allowlist" do
      result = confined('cat "$HOME/credentials" secret.key 2>/dev/null; echo "token=${REANIMATOR_GITHUB_TOKEN:-none} ci=${CI:-none}"')

      expect(result.output).not_to include("token\n")
      expect(result.output).to include("token=none ci=none")
    end

    it "leaves nothing running once the check ends" do
      confined("(sleep 1; touch late) >/dev/null 2>&1 &")
      sleep 2

      expect(File.exist?(File.join(workspace, "late"))).to be(false)
    end

    it "cannot be undone from inside" do
      result = confined('umount "$HOME" 2>/dev/null && echo lifted; ' \
        'unshare --user --map-root-user --mount sh -c "umount $HOME || mount -o remount,rw /" 2>/dev/null && echo lifted; echo checked')

      expect(result.output).to include("checked")
      expect(result.output).not_to include("lifted")
    end

    # A home outside /tmp, as a real one is, so the private /tmp alone
    # cannot be what hides it.
    it "hides credential files inside a kept toolchain directory under a real home" do
      root = File.expand_path("../../tmp/confinement-spec-#{Process.pid}", __dir__)
      FileUtils.mkdir_p([File.join(root, ".gem"), File.join(root, ".bundle")])
      File.write(File.join(root, ".gem", "credentials"), "rubygems_SECRET")
      File.write(File.join(root, ".bundle", "config"), "BUNDLE_X__COM: user:SECRET")
      File.write(File.join(root, ".gem", "kept"), "kept")
      env = Reanimator::CheckEnvironment.base.merge("HOME" => root, "GEM_HOME" => File.join(root, ".gem"),
        "BUNDLE_PATH" => File.join(root, ".bundle"))
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: env, secrets: Reanimator::Secrets.none,
        limits: Reanimator::ResourceLimits.default, net: false)
      result = Reanimator::BoundedCommand.run('cd "$HOME" && cat .gem/kept; cat .gem/credentials .bundle/config; echo end',
        chdir: workspace, timeout: 20, env: env, prefix: prefix)

      expect(result.output).to include("kept").and include("end")
      expect(result.output).not_to include("SECRET")
    ensure
      FileUtils.rm_rf(root) if root
    end

    def not_include(text) = satisfy { |actual| !actual.include?(text) }

    # Runs a command in a copy of the checkout, as a baseline does.
    def checked(origin, command, host: {}, secrets: Reanimator::Secrets.none)
      env = Reanimator::CheckEnvironment.base.merge(host)
      Reanimator::Isolation.copy(origin, env: env, secrets: secrets, links_out: ->(target) { Reanimator::Confinement::Linux.reaches?(target, origin, env) }) do |copy|
        prefix = Reanimator::Confinement::Linux.prefix(workspace: copy, host: env, secrets: secrets, origin: origin,
          limits: Reanimator::ResourceLimits.default, net: false, filtered_dir: make_repo)
        result = Reanimator::BoundedCommand.run(command, chdir: copy, timeout: 20, env: Reanimator::CheckEnvironment.for(env), prefix: prefix)
        [result.output.sub(/\Areanimator-confinement\[\h+\]: started\n/, ""), Dir.children(copy)]
      end
    end

    # A directory outside /tmp, where only the mount can be what stands
    # there. This repository may itself be under the account's home, which
    # would be masked with all of it, so another stands for the home here.
    def visible_directory
      path = File.expand_path("../../tmp/confinement-place-#{Process.pid}-#{rand(1_000_000)}", __dir__)
      FileUtils.mkdir_p("#{path}/home")
      path = File.realpath(path)
      allow(Reanimator::Confinement::Linux).to receive(:homes).and_return(["#{path}/home"])
      yield path
    ensure
      FileUtils.rm_rf(path)
    end

    it "runs the check in the copy at the checkout's path, wherever that is" do
      allow(Reanimator.logger).to receive(:warn)
      visible_directory do |outside|
        home = "#{outside}/home"
        {"elsewhere" => ["#{outside}/co", {}], "under /tmp" => [File.realpath(make_repo), {}], "home itself" => [home, {"HOME" => home}],
         "under home" => ["#{home}/work/co", {"HOME" => home}], "under /dev/shm" => ["/dev/shm/reanimator-spec-#{Process.pid}/co", {}],
         "with an odd name" => ["#{outside}/a b'c\n$(touch x)\tcaf\xE9", {}]}.each do |name, (origin, host)|
          FileUtils.mkdir_p("#{origin}/.git")
          File.write("#{origin}/.git/original", "")
          File.write("#{origin}/file", "content")
          output, left = checked(origin, 'cat "$PWD/file"; echo; ls -A; echo new > made; [ "$(pwd -P)" = "$PWD" ] && echo same', host: host)
          expect(output.b).to eq("content\nfile\nsame\n".b), "#{name}: #{output}"
          expect(left).to contain_exactly("file", "made"), name
          expect(File.exist?("#{origin}/made")).to be(false), name
        end
      ensure
        FileUtils.rm_rf("/dev/shm/reanimator-spec-#{Process.pid}")
      end
    end

    it "runs a check whose checkout is in the user's runtime directory, and hides the rest of that" do
      visible_directory do |outside|
        FileUtils.mkdir_p("#{outside}/run/app")
        File.write("#{outside}/run/app/file", "content")
        File.write("#{outside}/run/bus", "socket")
        allow(Reanimator::Confinement::Linux).to receive(:runtime_dir).and_return("#{outside}/run")
        output, = checked("#{outside}/run/app", "cat file; echo; ls ..; echo new > made && echo wrote; touch ../x 2>/dev/null || echo sealed")
        expect(output).to eq("content\napp\nwrote\nsealed\n")
      end
    end

    it "stops a check whose checkout is itself declared a secret" do
      visible_directory do |outside|
        FileUtils.mkdir_p("#{outside}/co")
        output, = checked("#{outside}/co", "echo ran", secrets: Reanimator::Secrets.new(paths: ["#{outside}/co"]))
        expect(output).to include("holds the check's workspace").and not_include("ran\n")
      end
    end

    it "keeps a declared secret around the checkout hidden, and the checkout in it usable" do
      visible_directory do |outside|
        FileUtils.mkdir_p("#{outside}/vault/co")
        File.write("#{outside}/vault/key", "TOKEN")
        File.write("#{outside}/vault/co/file", "content")
        output, = checked("#{outside}/vault/co", "cat file; echo; ls -A ..; cat ../key; chmod u+w ..; touch ../x && echo outside; echo new > made && echo wrote",
          secrets: Reanimator::Secrets.new(paths: ["#{outside}/vault"]))
        expect(output).to start_with("content\nco\n").and end_with("wrote\n")
        expect(output).not_to include("TOKEN")
        expect(output).not_to include("outside\n")
        expect(Dir.children("#{outside}/vault")).to contain_exactly("co", "key")
      end
    end

    # What recorded the checkout's path goes on working: this is why the copy
    # stands there. Rounds 3 to 7 of the review of #36 each found something
    # else that recorded it.
    it "leaves every record of the checkout's path true" do
      allow(Reanimator.logger).to receive(:warn)
      visible_directory do |outside|
        co = "#{outside}/co"
        FileUtils.mkdir_p(["#{co}/venv/bin", "#{co}/lib", "#{outside}/shared/bin"])
        {"#{co}/venv/bin/activate" => "# no #!\nPATH=#{co}/venv/bin:$PATH\n", "#{co}/venv/bin/tool" => "#!#{co}/venv/bin/sh\necho tool\n",
         "#{outside}/shared/bin/mine" => "#!/bin/sh\necho mine\n", "#{co}/lib/x" => "x\n", "#{outside}/pth" => "#{co}/lib"}.each { |path, text| File.write(path, text) }
        File.chmod(0o755, "#{co}/venv/bin/tool", "#{outside}/shared/bin/mine")
        File.symlink("/bin/sh", "#{co}/venv/bin/sh")
        File.symlink("#{outside}/shared/bin", "#{co}/bin")

        output, = checked(co, %(. venv/bin/activate && tool; venv/bin/tool; mine; cat "$(cat #{outside}/pth)/x"; echo "$GEM_HOME"),
          host: {"PATH" => "#{co}/bin:#{ENV["PATH"]}", "GEM_HOME" => "#{co}/gems"})
        expect(output).to eq("tool\ntool\nmine\nx\n#{co}/gems\n")
      end
    end

    it "shows a config a link leads out to with its settings and without its credentials" do
      allow(Reanimator.logger).to receive(:warn)
      visible_directory do |outside|
        FileUtils.mkdir_p("#{outside}/co/.bundle")
        File.write("#{outside}/shared", %(BUNDLE_JOBS: "4"\nBUNDLE_X__COM: "x:TOKEN"\n))
        File.symlink("#{outside}/shared", "#{outside}/co/.bundle/config")
        expect(checked("#{outside}/co", "cat .bundle/config").first).to eq(%(BUNDLE_JOBS: "4"\n))
      end
    end

    # Review of #36: dropping `local.<gem>` broke `bundle exec` in a project
    # that develops a git gem beside it ("is not yet checked out").
    it "runs a project with a local git override of a gem, confined as unconfined" do
      foo = File.join(workspace, "engines/foo")
      FileUtils.mkdir_p(foo)
      File.write(File.join(foo, "foo.rb"), "module Foo; V = :confined_ok; end\n")
      File.write(File.join(foo, "foo.gemspec"), 'Gem::Specification.new { |s| s.name = "foo"; s.version = "0.1"; ' \
        's.summary = "x"; s.authors = ["a"]; s.files = ["foo.rb"]; s.require_paths = ["."] }' + "\n")
      git = ->(*args) { system("git", "-C", foo, "-c", "user.name=a", "-c", "user.email=a@b", *args, out: File::NULL, err: File::NULL) }
      git.call("init", "-q", "-b", "main") && git.call("add", "-A") && git.call("commit", "-qm", "i")
      File.write(File.join(workspace, "Gemfile"), %(gem "foo", git: "https://example.invalid/foo.git", branch: "main"\n))
      FileUtils.mkdir_p(File.join(workspace, ".bundle"))
      File.write(File.join(workspace, ".bundle/config"),
        %(---\nBUNDLE_LOCAL__FOO: "#{foo}"\nBUNDLE_PATH: "vendor/bundle"\nBUNDLE_GITHUB__COM: "x:TOKEN"\n))
      Reanimator::Isolation.filter_bundler_files(workspace, nil)
      env = Reanimator::CheckEnvironment.base.merge("BUNDLE_APP_CONFIG" => File.join(workspace, ".bundle"))
      env = env.reject { |name, _| name == "BUNDLE_GEMFILE" || name == "BUNDLE_PATH" }
      installed = Bundler.with_unbundled_env do
        system(env.merge("BUNDLE_GEMFILE" => nil, "BUNDLE_PATH" => nil), "bundle", "install", "--quiet", chdir: workspace,
          out: File::NULL, err: File::NULL)
      end
      skip "bundle install could not run here" unless installed
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: env, secrets: Reanimator::Secrets.none,
        limits: Reanimator::ResourceLimits.default, net: true, filtered_dir: make_repo)
      result = Reanimator::BoundedCommand.run(%(bundle exec ruby -e 'require "foo"; puts Foo::V'), chdir: workspace,
        timeout: 60, env: Reanimator::CheckEnvironment.for(env), prefix: prefix)

      expect(result.output).to include("confined_ok")
      expect(File.read(File.join(workspace, ".bundle/config"))).not_to include("TOKEN")
    end

    it "stops a check whose declared secret holds its workspace, rather than running it with the secret visible" do
      secrets = Reanimator::Secrets.new(paths: [File.dirname(File.realpath(workspace))])
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: Reanimator::CheckEnvironment.base,
        secrets: secrets, limits: Reanimator::ResourceLimits.default, net: false)
      result = Reanimator::BoundedCommand.run("echo ran", chdir: workspace, timeout: 20, prefix: prefix)

      expect(result.exit_code).to eq(Reanimator::Confinement::Linux::SETUP_FAILED)
      expect(result.output).not_to include("ran")
    end

    it "holds the check to the process limit and leaves it no capabilities" do
      limits = Reanimator::ResourceLimits.new(processes: 16)
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: Reanimator::CheckEnvironment.base,
        secrets: Reanimator::Secrets.none, limits: limits, net: false)
      result = Reanimator::BoundedCommand.run(
        "grep CapEff /proc/self/status; (for i in $(seq 40); do sleep 1 & done; set -- /proc/[0-9]*; echo $# > n) " \
          ">/dev/null 2>&1; r=0; [ ! -f n ] || read -r r < n; echo \"running=$r\"",
        chdir: workspace, timeout: 20, env: Reanimator::CheckEnvironment.base, prefix: prefix
      )

      expect(result.output).to match(/CapEff:\s*0+$/)
      expect(result.output[/running=(\d+)/, 1].to_i).to be <= 16
    end

    it "gives the check no other terminal to write to, though the host has one open" do
      require "pty"
      PTY.open do |primary, _replica|
        expect(confined("ls -A /dev/pts | grep -v '^ptmx$' || echo none").output.lines.last.strip).to eq("none")
        primary.close
      end
    end

    it "masks home when the check's own environment has none" do
      outside = File.expand_path("../../tmp/confinement-home-#{Process.pid}", __dir__)
      FileUtils.mkdir_p(File.join(outside, ".ssh"))
      File.write(File.join(outside, ".ssh", "id_rsa"), "PRIVATE-KEY")
      host = Reanimator::CheckEnvironment.base.merge("HOME" => outside)
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: host, secrets: Reanimator::Secrets.none,
        limits: Reanimator::ResourceLimits.default, net: false)
      result = Reanimator::BoundedCommand.run("cat #{outside}/.ssh/id_rsa 2>&1; echo end", chdir: workspace, timeout: 20,
        env: Reanimator::CheckEnvironment.for(host, drop: %w[HOME]), prefix: prefix)

      expect(result.output).to include("end")
      expect(result.output).not_to include("PRIVATE-KEY")
    ensure
      FileUtils.rm_rf(outside) if outside
    end

    it "joins a session keyring of its own, so the invoking session's keys are out of reach" do
      parent = Reanimator::SessionKeyring.current
      skip "the keyring is out of reach here (#{parent.inspect})" unless parent.is_a?(Integer)

      result = confined(%(ruby -e 'p(begin; syscall(#{Reanimator::SessionKeyring.number}, 0, -3, 0); rescue SystemCallError => e; e.class; end)'))
      expect(result.output.strip).not_to eq(parent.to_s)
    end

    it "masks the account's home when Reanimator runs with no HOME" do
      passwd = Etc.getpwuid(Process.uid).dir
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: Reanimator::CheckEnvironment.base.except("HOME"),
        secrets: Reanimator::Secrets.none, limits: Reanimator::ResourceLimits.default, net: false)
      result = Reanimator::BoundedCommand.run(%(grep -E " #{passwd} .*- tmpfs " /proc/self/mountinfo >/dev/null && echo MASKED),
        chdir: workspace, timeout: 20, env: {"PATH" => ENV["PATH"]}, prefix: prefix)

      expect(result.output).to include("MASKED")
    end

    it "gives the check only the devices a check needs" do
      devices = confined("ls -A /dev").output.lines.last(20).map(&:strip).reject { |line| line.include?("reanimator-confinement") }

      expect(devices).to match_array(%w[fd full null ptmx pts random shm stderr stdin stdout tty urandom zero])
    end

    it "lets the CPU limit end a single-program check with SIGXCPU, which PID 1 would drop" do
      limits = Reanimator::ResourceLimits.new(cpu_seconds: 1)
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: Reanimator::CheckEnvironment.base,
        secrets: Reanimator::Secrets.none, limits: limits, net: false)
      result = Reanimator::BoundedCommand.run(%(exec ruby -e 'loop {}'), chdir: workspace, timeout: 20,
        env: Reanimator::CheckEnvironment.base, prefix: prefix, rlimits: limits.spawn_options)

      expect(limits.met_by(result)).to eq(:cpu_seconds)
      # SIGXCPU at the soft limit (128 + 24), not SIGKILL at the hard one;
      # wall-clock time is no measure of that on a busy runner.
      expect(result.exit_code).to eq(152)
    end

    it "lets a check that signals itself end as it would anywhere" do
      result = confined(%(ruby -e 'Process.kill(:TERM, Process.pid); sleep 1; puts :alive'))

      expect(result.output).not_to include("alive")
    end

    # Review of #33, round 3: killing Reanimator outright left the
    # confined check running.
    it "ends the confined check when Reanimator is killed outright" do
      script = <<~RUBY
        require "reanimator"
        prefix = Reanimator::Confinement::Linux.prefix(workspace: #{workspace.inspect}, secrets: Reanimator::Secrets.none,
          limits: Reanimator::ResourceLimits.default, net: false)
        Reanimator::BoundedCommand.run("sleep 2; touch late", chdir: #{workspace.inspect}, timeout: 60,
          env: Reanimator::CheckEnvironment.base, prefix: prefix)
      RUBY
      pid = Process.spawn(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)
      sleep 1
      Process.kill(:KILL, pid)
      Process.wait(pid)
      sleep 3

      expect(File.exist?(File.join(workspace, "late"))).to be(false)
    end

    # Review of #33, round 4: the waiting shell kept the started line, and
    # with it the nonce, in its argv as PID 1, readable from /proc/1/cmdline.
    it "leaves the run's nonce in no process's command line or environment" do
      nonce = "n0nce#{SecureRandom.hex(8)}"
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, host: Reanimator::CheckEnvironment.base,
        secrets: Reanimator::Secrets.none, limits: Reanimator::ResourceLimits.default, net: false, nonce: nonce)
      result = Reanimator::BoundedCommand.run("cat /proc/[0-9]*/cmdline /proc/[0-9]*/environ 2>/dev/null | tr '\\0' ' '",
        chdir: workspace, timeout: 20, env: Reanimator::CheckEnvironment.base, prefix: prefix)

      expect(result.output).to start_with(Reanimator::Confinement.started_line(nonce))
      expect(result.output.scan(nonce).size).to eq(1)
    end

    # Review of #33, round 5: nothing pinned that the descriptor carrying
    # the started line is closed before the check runs.
    it "leaves the descriptor that carried the started line closed, in the check and in the shell waiting for it" do
      result = confined("[ -e /proc/self/fd/3 ] && echo CHECK-HAS-FD3; [ -e /proc/1/fd/3 ] && echo WAITER-HAS-FD3; echo done")

      expect(result.output).to include("done")
      expect(result.output).not_to include("HAS-FD3")
    end

    it "denies the network in the same prefix when egress is denied" do
      result = confined(Reanimator::EgressControl::LOOPBACK_ONLY, net: true)

      expect(result).to be_success
    end
  end
end
