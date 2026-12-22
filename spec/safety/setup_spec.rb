# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

# `script/safety/setup --check` and claude-safe, against a scratch repository
# and home with stand-ins for OrbStack, Docker and sysctl.
RSpec.describe "script/safety" do
  source = File.expand_path("../../script/safety", __dir__)

  around do |example|
    Dir.mktmpdir do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  define_method(:write) do |path, text|
    target = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, text)
    File.chmod(0o755, target)
  end

  define_method(:tool) { |name, body| write("bin/#{name}", "#!/bin/sh\n#{body}\n") }

  define_method(:git) do |*args|
    out, status = Open3.capture2e("git", "-C", "#{@dir}/repo", "-c", "user.name=t", "-c", "user.email=t@example.com",
      "-c", "commit.gpgsign=false", *args)
    raise out unless status.success?
  end

  define_method(:run_script) do |*command, **env|
    Open3.capture2e({"HOME" => "#{@dir}/home", "PATH" => "#{@dir}/bin:#{ENV["PATH"]}"}.merge(env.transform_keys(&:to_s)), *command)
  end

  describe "setup --check" do
    before do
      FileUtils.mkdir_p("#{@dir}/repo/script")
      FileUtils.cp_r(source, "#{@dir}/repo/script/safety")
      write("repo/.claude/settings.json", "reanimator-safety/guard")
      git("init", "--quiet", "--template=")
      git("add", ".")
      git("commit", "--quiet", "-m", "x")
      git("update-ref", "refs/remotes/origin/main", "HEAD")
      write("home/.local/share/reanimator-safety/guard", File.read("#{source}/guard"))
      write("home/.local/bin/claude-safe", File.read("#{source}/claude-safe"))
      orbstack
    end

    define_method(:orbstack) do |cpu: 8, memory: 16_384, running: "#{cpu} 16819314688", status: "Running"|
      config = "cpu: #{cpu}\\nmachine.docker.cpu: 0\\nmemory_mib: #{memory}\\n"
      tool("orb", "if [ \"$1\" = status ]; then echo #{status}; else printf '#{config}'; fi")
      tool("docker", "echo #{running}")
      tool("sysctl", 'if [ "$2" = hw.ncpu ]; then echo 18; else echo 51539607552; fi')
    end

    # Under a limit the check accepts: 2000, or the lower one this suite already
    # has (512 when Reanimator runs it confined), which cannot be raised.
    define_method(:check) do |*flags|
      hard = Process.getrlimit(:NPROC).last
      limit = [hard, 2000].min
      Open3.capture2e({"HOME" => "#{@dir}/home", "PATH" => "#{@dir}/bin:#{ENV["PATH"]}"},
        "#{@dir}/repo/script/safety/setup", "--check", *flags, rlimit_nproc: [limit, limit])
    end

    it "prints only ok lines when everything is in place" do
      out, status = check
      expect(out.lines).to all(start_with("ok ")), out
      expect(status.exitstatus).to eq(0)
      expect(check("--quiet").first).to eq("")
    end

    {
      "an uncapped CPU" => [{cpu: 18}, "CPU is not capped (18 of 18)"],
      "an unset CPU" => [{cpu: 0}, "CPU is not capped"],
      "uncapped memory" => [{memory: 49_152}, "memory (MiB) is not capped"],
      "a cap it cannot read" => [{cpu: "?"}, "could not read OrbStack's CPU cap"],
      "a saved cap that is not running yet" => [{running: "18 16819314688"}, "restart OrbStack"],
      "a saved memory cap that is not running yet" => [{running: "8 51539607552"}, "restart OrbStack"],
      "a cap too large to compare" => [{cpu: "9" * 30}, "could not read OrbStack's CPU cap"],
      "a running engine that does not answer" => [{running: ""}, "did not say"]
    }.each do |name, (settings, message)|
      it "reports #{name}" do
        orbstack(**settings)
        out, status = check("--quiet")
        expect(out).to include(message)
        expect(out).not_to include("are blocked until")
        expect(status.exitstatus).to eq(1)
      end
    end

    it "says so when it cannot even find its repository" do
      tool("git", "exit 1")
      out, status = check("--quiet")
      expect(out).to include("the check itself failed")
      expect(status.exitstatus).to eq(1)
    end

    it "does not take an unreadable machine size for a cap" do
      tool("sysctl", "echo unknown")
      out, status = check("--quiet")
      expect(out).to include("could not read OrbStack's CPU cap", "could not read OrbStack's memory (MiB) cap")
      expect(status.exitstatus).to eq(1)
    end

    it "asks the engine unless OrbStack says it is stopped" do
      orbstack(running: "18 51539607552", status: "'OrbStack is running'")
      expect(check.first).to include("restart OrbStack")
    end

    it "says so when the check itself dies" do
      tool("grep", "kill -TERM $PPID")
      out, status = check("--quiet")
      expect(out).to include("the check itself failed")
      expect(status).not_to be_success
    end

    it "judges a stopped OrbStack by its saved caps, without asking the engine" do
      orbstack(running: "18 1", status: "Stopped")
      expect(check.last.exitstatus).to eq(0)
    end

    it "reports a changed guard, a changed launcher and a checkout without the hook" do
      write("home/.local/share/reanimator-safety/guard", "exit 0")
      write("home/.local/bin/claude-safe", "exit 0")
      write("repo/.claude/settings.json", "{}")
      out, status = check
      expect(out).to include("installed guard differs", "installed claude-safe differs", "does not register the guard")
      expect(status.exitstatus).to eq(1)
    end

    # What else can answer to the name origin/main, each holding a guard that
    # allows everything. Installed and checked copies must still be main's.
    describe "when something else answers for main" do
      let(:guard) { "#{@dir}/home/.local/share/reanimator-safety/guard" }

      before do
        out, status = Open3.capture2e("git", "clone", "--quiet", "--bare", "--template=", "#{@dir}/repo", "#{@dir}/origin.git")
        raise out unless status.success?
        git("remote", "add", "origin", "#{@dir}/origin.git")
        git("branch", "-M", "main")
        git("push", "--quiet", "--no-verify", "origin", "main")
        write("repo/script/safety/guard", "exit 0\n")
        git("commit", "--quiet", "--no-verify", "-am", "hostile")
        git("branch", "hostile")
        git("reset", "--quiet", "--hard", "HEAD~1")
      end

      # Installs over the hostile guard, which --check must have told apart.
      define_method(:expect_mains_guard) do |**env|
        FileUtils.rm_f(guard) # an installed one is read-only
        write("home/.local/share/reanimator-safety/guard", "exit 0\n")
        out, = run_script("#{@dir}/repo/script/safety/setup", "--check", **env)
        expect(out).to match(/installed guard (differs|cannot be checked)/)
        out, = run_script("#{@dir}/repo/script/safety/setup", **env)
        expect(out).to match(/^installed .*guard \(from origin/)
        expect(File.read(guard)).to eq(File.read("#{source}/guard"))
      end

      it "ignores a tag and a branch named origin/main" do
        git("tag", "--no-sign", "origin/main", "hostile")
        expect_mains_guard
        git("tag", "-d", "origin/main")
        git("branch", "origin/main", "hostile")
        expect_mains_guard
      end

      it "ignores a tag with the full name of a ref that was never fetched" do
        git("update-ref", "-d", "refs/remotes/origin/main")
        git("tag", "--no-sign", "refs/remotes/origin/main", "hostile")
        expect_mains_guard
      end

      # `git show :path` reads the index, so an empty commit would let the
      # checked-out branch vouch for its own guard.
      it "does not let the checked-out branch vouch for a guard when main was never fetched" do
        git("checkout", "--quiet", "hostile")
        git("update-ref", "-d", "refs/remotes/origin/main")
        FileUtils.rm_f(guard)
        write("home/.local/share/reanimator-safety/guard", "exit 0\n")
        out, status = run_script("#{@dir}/repo/script/safety/setup", "--check")
        expect([status.exitstatus, out]).to match([1, /installed guard cannot be checked/])
      end

      it "says so when it cannot read main's copy" do
        write("bin/git", "#!/bin/sh\ncase \"$*\" in *cat-file*|*' show '*) exit 1 ;; esac\nPATH=\"${PATH#*:}\" exec git \"$@\"\n")
        expect(run_script("#{@dir}/repo/script/safety/setup", "--check").first).to include("could not read guard from origin/main")
        expect(run_script("#{@dir}/repo/script/safety/setup").first).to include("could not read script/safety/guard from origin/main")
      end

      it "neither installs nor vouches for a guard a checkout can change" do
        share = File.dirname(guard)
        FileUtils.rm_rf(share)
        File.symlink("#{@dir}/repo/script/safety", share)
        expect(run_script("#{@dir}/repo/script/safety/setup", "--check").first).to include("guard is reached through a link")
        out, status = run_script("#{@dir}/repo/script/safety/setup")
        expect([status.exitstatus, out]).to match([1, /refusing to install there/])

        FileUtils.rm_f(share)
        FileUtils.cp_r("#{@dir}/repo/script/safety", "#{@dir}/elsewhere") # another worktree, say
        File.symlink("#{@dir}/elsewhere", share)
        expect(run_script("#{@dir}/repo/script/safety/setup", "--check").first).to include("guard is reached through a link")

        FileUtils.rm_f(share)
        FileUtils.rm_rf("#{@dir}/home/.local/bin")
        File.symlink("#{@dir}/repo/script/safety", "#{@dir}/home/.local/bin")
        expect(run_script("#{@dir}/repo/script/safety/setup").first).to match(/claude-safe is reached.*refusing to install/)
      end

      it "ignores a replace ref" do
        git("replace", "main", "hostile")
        expect_mains_guard
      end

      it "ignores another repository named by git's own variables" do
        out, status = Open3.capture2e("git", "clone", "--quiet", "--template=", "--branch", "hostile", "#{@dir}/repo", "#{@dir}/other")
        raise out unless status.success?
        [%w[branch -M main], ["remote", "set-url", "origin", "#{@dir}/other"], %w[fetch --quiet]].each do |args|
          raise args.inspect unless system("git", "-C", "#{@dir}/other", *args)
        end
        expect_mains_guard(GIT_DIR: "#{@dir}/other/.git")
        expect_mains_guard(GIT_REFERENCE_BACKEND: "files://#{@dir}/other/.git")
        git("push", "--quiet", "--no-verify", "origin", "hostile:refs/namespaces/x/refs/heads/main")
        expect_mains_guard(GIT_NAMESPACE: "x")
      end

      it "installs the newest main in a clone that follows another branch" do
        git("config", "remote.origin.fetch", "+refs/heads/topic:refs/remotes/origin/topic")
        git("update-ref", "refs/remotes/origin/main", "hostile")
        FileUtils.rm_f(guard)
        run_script("#{@dir}/repo/script/safety/setup")
        expect(File.read(guard)).to eq(File.read("#{source}/guard"))
      end

      it "does not take a directory named origin for the remote" do
        out, status = Open3.capture2e("git", "clone", "--quiet", "--bare", "--template=", "#{@dir}/repo", "#{@dir}/repo/origin")
        raise out unless status.success?
        git("remote", "remove", "origin")
        FileUtils.rm_f(guard)
        out, status = run_script("#{@dir}/repo/script/safety/setup")
        expect([status.exitstatus, out]).to match([1, /could not fetch origin\/main/])
        expect(File).not_to exist(guard)
      end

      it "replaces a guard that cannot run, and refuses or reports one it cannot own" do
        File.chmod(0o444, guard)
        expect(run_script("#{@dir}/repo/script/safety/setup").first).to match(/^installed .*guard/)
        expect(File).to be_executable(guard)

        FileUtils.rm_f(guard)
        File.symlink("#{@dir}/repo/script/safety/guard", guard)
        expect(run_script("#{@dir}/repo/script/safety/setup", "--check").first).to include("installed guard is a symlink")
        out, status = run_script("#{@dir}/repo/script/safety/setup")
        expect([status.exitstatus, out]).to match([1, /refusing to write/])
        FileUtils.rm_f(guard)
        FileUtils.mkdir_p(guard)
        out, status = run_script("#{@dir}/repo/script/safety/setup")
        expect([status.exitstatus, out]).to match([1, /refusing to write/])
        expect(Dir.children(guard)).to be_empty
      end
    end

    it "does not wait for a helper that outlives an OrbStack command" do
      tool("orb", "[ \"$1\" != status ] || { echo Stopped; exit; }; printf 'cpu: 8\\nmemory_mib: 16384\\n'; sleep 30 &")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(check("--quiet").first).to eq("")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 20
    end

    it "gives up on an OrbStack that hangs and ignores the alarm" do
      tool("orb", "[ \"$1\" != status ] || { echo Stopped; exit; }; trap '' ALRM TERM; sleep 60")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(check("--quiet").first).to include("could not read OrbStack's CPU cap")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 25
    end
  end

  describe "claude-safe", if: File.executable?("/bin/zsh") && File.executable?("/usr/sbin/taskpolicy") do
    before { tool("claude", "ulimit -Hu; ulimit -Su") }

    it "starts claude under the limit it was given" do
      out, status = run_script("#{source}/claude-safe", REANIMATOR_SAFE_NPROC: "1900")
      expect([out, status.exitstatus]).to eq(["1900\n1900\n", 0])
    end

    %w[unlimited hard abc -1 0 12x 4001].each do |value|
      it "refuses a limit of #{value}" do
        out, status = run_script("#{source}/claude-safe", REANIMATOR_SAFE_NPROC: value)
        expect(out).to include("not a whole number")
        expect(status.exitstatus).to eq(1)
      end
    end
  end
end
