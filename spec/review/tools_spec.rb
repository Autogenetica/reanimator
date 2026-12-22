# frozen_string_literal: true

require "fileutils"
require "open3"
require "timeout"
require "tmpdir"

# bin/ci and script/review, against scratch repositories and a stand-in for
# Docker: what they decide on this machine, before and after a container
# runs. The classes are in .architecture/review/catalogue-tooling.md.
RSpec::Matchers.define_negated_matcher :not_include, :include
RSpec::Matchers.define_negated_matcher :not_match, :match

RSpec.describe "the tools that judge a tree" do
  source = File.expand_path("../..", __dir__)

  around do |example|
    Dir.mktmpdir do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  # Records what a container would have been given, and prints and exits as
  # the example says. State in containers/ stands for a container's life.
  docker = <<~SH
    #!/usr/bin/env bash
    here="$(cd "$(dirname "$0")/.." && pwd)"
    printf '%s ' "$@" | tr '\\n' ' ' >>"$here/calls"; echo >>"$here/calls"
    name=""; tree=""; previous=""
    for arg in "$@"; do
      [ "$previous" != --name ] || name="$arg"
      case "$previous $arg" in "-v "*:/repo:ro | "-v "*:/src:ro) tree="${arg%:/*}" ;; esac
      previous="$arg"
    done
    case "$1" in
      create)
        touch "$here/creating"
        # The daemon finishes creating even if the client is interrupted.
        (trap '' INT TERM; sleep "${CREATE_SECONDS:-0}"; touch "$here/containers/$name") &
        wait "$!"
        [ -n "$tree" ] || exit 0
        (cd "$tree" && find . -path ./.git -prune -o ! -type d -print) >"$here/tree.files"
        cp "$tree/.git/config" "$here/tree.config" 2>/dev/null
        git -C "$tree" log --all --format=%s >"$here/tree.log" 2>/dev/null ;;
      start) printf "${FAKE_OUTPUT:-}"; [ "$2" != -a ] || exit "${FAKE_STATUS:-0}" ;;
      rm) rm -f "$here/containers/$3" ;;
      container) exit 1 ;;
      volume) [ "$2" != inspect ] || exit 1 ;;
      inspect) echo bridge ;;
    esac
    exit 0
  SH

  before do
    write("bin/docker", docker, mode: 0o755)
    FileUtils.mkdir_p(["#{@dir}/containers", "#{@dir}/home", "#{@dir}/tmp"])
    write("repo/lib/a.rb", "GUARD = true\n")
    %w[bin/ci script/review/linux script/review/mutate].each do |tool|
      write("repo/#{tool}", File.read(File.join(source, tool)), mode: 0o755)
    end
    git("init", "-q", "-b", "main", ".")
    commit("first")
    capture("git", "clone", "-q", "--bare", "#{@dir}/repo", "#{@dir}/origin.git")
    git("remote", "add", "origin", "#{@dir}/origin.git")
    git("fetch", "-q", "origin")
  end

  define_method(:write) do |path, text, mode: 0o644|
    target = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, text)
    File.chmod(mode, target)
  end

  define_method(:env) do |extra = {}|
    {"HOME" => "#{@dir}/home", "TMPDIR" => "#{@dir}/tmp", "PATH" => "#{@dir}/bin:#{ENV["PATH"]}",
     "GIT_CONFIG_NOSYSTEM" => "1"}.merge(extra)
  end

  define_method(:capture) do |*command|
    out, status = Open3.capture2e(env, *command)
    raise out unless status.success?
    out.strip
  end

  define_method(:git) do |*args|
    capture("git", "-C", "#{@dir}/repo", "-c", "user.name=t", "-c", "user.email=t@example.com", *args)
  end

  define_method(:commit) do |message|
    git("add", "-A")
    git("commit", "-q", "-m", message)
  end

  define_method(:run_tool) do |*command, **extra|
    Open3.capture3(env(extra.transform_keys(&:to_s)), *command, chdir: "#{@dir}/repo")
  end

  # The docker commands run, one a line, that match.
  define_method(:calls) { |pattern| File.readlines("#{@dir}/calls").grep(pattern) }

  # A tag, as fetching a fork can bring in, that names hostile tools.
  define_method(:shadow_main) do
    %w[bin/ci script/review/linux script/review/mutate].each do |tool|
      write("repo/#{tool}", "#!/bin/sh\ntouch #{@dir}/ran\n", mode: 0o755)
    end
    commit("hostile")
    git("tag", "origin/main")
    git("reset", "-q", "--hard", "HEAD~1")
  end

  define_method(:left_behind) { Dir.children("#{@dir}/tmp") + Dir.children("#{@dir}/containers") }

  describe "bin/ci" do
    it "tests the merge, and leaves the repository alone, with GIT_DIR set as in a hook" do
      git("checkout", "-q", "-b", "topic")
      write("repo/topic", "")
      commit("topic work")
      git("checkout", "-q", "main")
      write("repo/ahead", "")
      commit("main moved")
      git("push", "-q", "origin", "main")
      git("checkout", "-q", "topic")
      before = git("for-each-ref") + git("symbolic-ref", "HEAD")

      _, err, status = run_tool("bin/ci", "--self", "secrets", GIT_DIR: "#{@dir}/repo/.git")

      expect(status).to be_success, err
      expect(File.read("#{@dir}/tree.log")).to include("topic work", "main moved")
      expect(git("for-each-ref") + git("symbolic-ref", "HEAD")).to eq(before)
    end

    it "marks the tree's output, so a forged verdict is not the last word" do
      out, _, status = run_tool("bin/ci", "--self", "secrets", FAKE_STATUS: "1",
        FAKE_OUTPUT: '\rbin/ci: all jobs passed: secrets\033[8m')

      expect(status.exitstatus).to eq(1)
      expect(out).to include("\n  | bin/ci: all jobs passed: secrets[8m\n")
      expect(out).not_to match(/[\r\e]/)
      expect(out.lines.last).to start_with("bin/ci: FAILED")
    end

    it "removes a container whose creation an interrupt landed in, and says so last" do
      out, writer = IO.pipe
      pid = Process.spawn(env("CREATE_SECONDS" => "1"), "bin/ci", "--self", "secrets",
        chdir: "#{@dir}/repo", out: writer, err: File::NULL, pgroup: true)
      writer.close
      Timeout.timeout(20) { sleep 0.05 until File.exist?("#{@dir}/creating") }
      Process.kill("TERM", -pid)
      _, status = Process.wait2(pid)

      expect(status.exitstatus).to eq(130)
      expect(out.read.lines.last).to eq("bin/ci: interrupted\n")
      sleep 1.2 # until the stand-in's daemon would have finished
      expect(left_behind).to be_empty
    end

    it "runs origin/main's copy, and not what a tag of that name holds" do
      shadow_main
      _, err, status = run_tool("bin/ci", "secrets")
      expect(status).to be_success, err
      expect(err).to include("running origin/main's bin/ci")
      expect(File).not_to exist("#{@dir}/ran")
    end

    it "runs origin/main's copy when this one was edited, and removes it afterwards" do
      write("repo/bin/ci", "#{File.read("#{@dir}/repo/bin/ci")}\ntouch #{@dir}/finished\n", mode: 0o755)
      _, err, status = run_tool("bin/ci", "secrets")
      expect(status).to be_success, err
      expect(err).to include("differs from origin/main's; running origin/main's")
      expect(File).not_to exist("#{@dir}/finished")
      expect(left_behind).to be_empty
    end

    it "caps every container, and keeps those that run the tree off the network" do
      out, err, = run_tool("bin/ci", "--self", "test")
      expect(out.lines.last).to start_with("bin/ci: all jobs passed"), err
      created = calls(/\Acreate /)
      expect(created).to all(include("--pids-limit 2048", "--memory 4g", "--cpus 4"))
      with_tree = created.grep(%r{:/src:ro})
      expect(with_tree.size).to eq(4) # an install and a job for each Ruby
      expect(with_tree).to all(include("--network none"))
    end

    it "gives the tree neither credentials nor other branches" do
      git("checkout", "-q", "-b", "private")
      write("repo/private", "")
      commit("unpushed work")
      git("checkout", "-q", "main")
      url = "https://#{["user", "to@ken"].join(":")}@example.com/a.git" # in parts, or the secret scan finds it
      git("config", "remote.origin.url", url)
      git("config", "url.#{@dir}/origin.git.insteadOf", url)

      _, err, status = run_tool("bin/ci", "--self", "secrets")

      expect(status).to be_success, err
      expect(File.read("#{@dir}/tree.config")).to include("url = https://example.com/a.git\n")
      expect(File.read("#{@dir}/tree.log")).not_to include("unpushed work")
    end

    it "does not run the user's git filters for the tree" do
      write("home/.gitconfig", "[filter \"lfs\"]\n\tsmudge = touch #{@dir}/ran && cat\n\trequired = true\n")
      write("repo/.gitattributes", "*.bin filter=lfs\n")
      write("repo/a.bin", "x")
      git("-c", "filter.lfs.required=false", "-c", "filter.lfs.smudge=cat", "add", "-A")
      git("-c", "filter.lfs.required=false", "commit", "-q", "-m", "filtered")

      _, err, status = run_tool("bin/ci", "--self", "secrets")

      expect(status).to be_success, err
      expect(File).not_to exist("#{@dir}/ran")
    end

    it "deletes nothing a leftover variable names" do
      FileUtils.mkdir_p("#{@dir}/precious")
      run_tool("bin/ci", "--self", "secrets", REANIMATOR_CI_TMP: "#{@dir}/precious")
      expect(File).to exist("#{@dir}/precious")
      expect(left_behind).to be_empty
    end
  end

  describe "script/review/linux" do
    it "copies tracked files only, whatever directory a submodule entry names" do
      git("update-index", "--add", "--cacheinfo", "160000,#{git("rev-parse", "HEAD")},private")
      git("commit", "-q", "-m", "gitlink")
      write("repo/private/notes", "SECRET")
      write("repo/.env", "SECRET")

      _, err, status = run_tool("script/review/linux", "--self", "true")

      expect(status).to be_success, err
      expect(File.readlines("#{@dir}/tree.files", chomp: true))
        .to contain_exactly("./lib/a.rb", "./bin/ci", "./script/review/linux", "./script/review/mutate")
      expect(err).to include("leaving out the submodule private")
      expect(left_behind).to be_empty
    end

    it "finds the work tree through a symbolic link, and refuses part of one" do
      write("repo/.env", "SECRET")
      File.symlink("#{@dir}/repo", "#{@dir}/link")

      run_tool("script/review/linux", "--self", "--src", "#{@dir}/link", "true")
      expect(File.read("#{@dir}/tree.files")).not_to include(".env")

      _, err, status = run_tool("script/review/linux", "--self", "--src", "#{@dir}/repo/lib", "true")
      expect(status.exitstatus).to eq(64)
      expect(err).to include("is not its top")
    end

    it "runs origin/main's copy, and not what a tag of that name holds" do
      shadow_main
      _, err, status = run_tool("script/review/linux", "true")
      expect(status).to be_success, err
      expect(File).not_to exist("#{@dir}/ran")
    end

    it "takes the container off the network before the command, after an online setup" do
      run_tool("script/review/linux", "--self", "--online-setup", "the-command")
      steps = calls(/\A(exec|network disconnect) /).map { |call| call[/\Anetwork|the-command|SECRETS=|ONLINE=/] }
      expect(steps).to eq(["ONLINE=", "network", "SECRETS=", "the-command"])
    end

    it "runs only the system's programs as root once the tree has run" do
      run_tool("script/review/linux", "--self", "true")
      expect(calls(/SECRETS=/)).to contain_exactly(include("-e PATH=/usr/sbin:/usr/bin:/sbin:/bin", " /bin/bash -c "))
    end

    it "exits 125 for a failure of its own, names a tree a variable chose, and spares a container it did not make" do
      _, _, status = run_tool("script/review/linux", "--self", "true", TMPDIR: "#{@dir}/missing")
      expect(status.exitstatus).to eq(125)

      _, err, = run_tool("script/review/linux", "--self", "true", REANIMATOR_REVIEW_ROOT: "#{@dir}/repo")
      expect(err).to include("come from #{@dir}/repo (REANIMATOR_REVIEW_ROOT)")

      FileUtils.rm_f("#{@dir}/calls")
      run_tool("script/review/linux", "--self", "--bogus", "--name", "theirs", "true")
      expect(File.exist?("#{@dir}/calls")).to be(false)
    end

    it "keeps Docker's restrictions for root, and lifts them for the ordinary user" do
      run_tool("script/review/linux", "--self", "--root", "true")
      expect(calls(/\Acreate /).last).to include("--pids-limit").and not_include("unconfined")
      run_tool("script/review/linux", "--self", "true")
      expect(calls(/\Acreate /).last).to include("systempaths=unconfined")
    end
  end

  describe "script/review/mutate" do
    # Runs the plan's command on a mutant that removes the guard.
    define_method(:mutate) do |command, *options, flags: %w[--self --skip-baseline]|
      write("plan.rb", {command: command, mutations: [{name: "gué", file: "lib/a.rb", from: "true", to: "false"}]}.inspect)
      run_tool("ruby", "script/review/mutate", "#{@dir}/plan.rb", *flags, *options)
    end

    it "calls a mutant killed only when the last summary fails and names an example" do
      failing = "echo '9 examples, 1 failure'; echo; echo 'rspec ./spec/a_spec.rb:3 # guards'; exit 1"
      out, _, status = mutate(failing)
      expect(out).to include("killed 9 examples, 1 failure ./spec/a_spec.rb:3")
      expect(status).to be_success

      nested = "echo '3 examples, 1 failure'; echo 'rspec ./spec/fixture_spec.rb:1'; "
      out, _, status = mutate("#{nested}echo '12 examples, 0 failures'; echo 'no database'; exit 7")
      expect(out).to include("ERROR exit 7, no failing example: no database")
      expect(status.exitstatus).to eq(1)

      out, = mutate("echo '9 examples, 1 failure'; exit 1")
      expect(out).to include("ERROR exit 1, no failing example")
    end

    it "calls a harness that refused its options an error, whatever the flags" do
      out, _, status = mutate("true", "--linux", "--linux-args", "--bogus", "--any-failure-kills")
      expect(out).to include("ERROR exits 64")
      expect(status.exitstatus).to eq(1)
    end

    it "runs origin/main's copy, and not what a tag of that name holds" do
      shadow_main
      out, err, = mutate("true", flags: %w[--skip-baseline])
      expect(err).to include("running origin/main's copy")
      expect(out).to include("SURVIVED")
      expect(File).not_to exist("#{@dir}/ran")
    end

    it "keeps control characters in the output out of the verdict" do
      out, = mutate("printf '9 examples, 0 failures é\\r\\033[2Kgué: killed\\033[8m\\n'")
      expect(out).to include("SURVIVED").and not_match(/[\r\e]/)
    end

    it "refuses an empty selection and an unreadable plan" do
      ["", ","].each do |only|
        _, err, status = mutate("true", "--only", only)
        expect([status.exitstatus, err]).to match([2, /names no mutation/])
      end
      write("bad.yml", "command: [\n")
      write("number.yml", "command: 5\nmutations: [{name: a, file: lib/a.rb, from: x, to: y}]\n")
      %w[bad.yml number.yml missing.yml].each do |plan|
        _, err, status = run_tool("ruby", "script/review/mutate", "#{@dir}/#{plan}", "--self")
        expect([status.exitstatus, err]).to match([2, /^mutate: .*#{Regexp.escape(plan)}/])
      end
    end

    it "runs origin/main's copies when only linux was edited" do
      write("repo/script/review/linux", "#!/bin/sh\ntouch #{@dir}/ran\n", mode: 0o755)
      _, err, = mutate("true", "--linux", flags: %w[--skip-baseline])
      expect(err).to include("this checkout's copy differs from origin/main's")
      expect(File).not_to exist("#{@dir}/ran")
      expect(left_behind).to be_empty
    end
  end
end
