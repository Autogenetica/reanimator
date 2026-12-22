# frozen_string_literal: true

require "fileutils"
require "json"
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
        [ -z "${CREATE_FAILS:-}" ] || exit 1
        # The daemon finishes creating even if the client is interrupted.
        (trap '' INT TERM; sleep "${CREATE_SECONDS:-0}"; touch "$here/containers/$name") &
        wait "$!"
        for arg in "$@"; do
          case "$arg" in
            *:/main.tar:ro) tar -tf "${arg%:/main.tar:ro}" >"$here/seed.files" ;;
            seccomp=*) cp "${arg#seccomp=}" "$here/seccomp.json" ;;
          esac
        done
        [ -n "$tree" ] || exit 0
        (cd "$tree" && find . -path ./.git -prune -o ! -type d -print) >"$here/tree.files"
        cp "$tree/.git/config" "$here/tree.config" 2>/dev/null
        git -C "$tree" log --all --format=%s >"$here/tree.log" 2>/dev/null ;;
      start) [ -z "${FAKE_BYTES:-}" ] || head -c "$FAKE_BYTES" /dev/zero | tr '\\0' x
        printf "${FAKE_OUTPUT:-}"; [ "$2" != -a ] || exit "${FAKE_STATUS:-0}" ;;
      rm) [ -z "${RM_FAILS:-}" ] || exit 1
        rm -f "$here/containers/$3" ;;
      container) [ -n "${NAME_TAKEN:-}" ] || exit 1 ;;
      volume) [ "$2" != inspect ] || { [ -n "${SEED_LABEL:-}" ] && echo "$SEED_LABEL"; } || exit 1 ;;
      network) echo gone >"$here/offline" ;;
      restart) rm -f "$here/offline" ;;
      inspect) [ -z "${INSPECT_FAILS:-}" ] || exit 1; [ -e "$here/offline" ] || echo "bridge " ;;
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

  # Without Bundler's variables: with them, mutate restores the PATH from
  # before Bundler, and runs the real docker.
  define_method(:env) do |extra = {}|
    bundler = ENV.keys.grep(/\ABUNDLE|\ARUBYOPT\z/).to_h { |name| [name, nil] }
    bundler.merge({"HOME" => "#{@dir}/home", "TMPDIR" => "#{@dir}/tmp", "PATH" => "#{@dir}/bin:#{ENV["PATH"]}",
     "GIT_CONFIG_NOSYSTEM" => "1"}).merge(extra)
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

  # The kernel ignores the family's high bits, so the rule must too.
  define_method(:expect_no_vsock) do
    rules = JSON.parse(File.read("#{@dir}/seccomp.json"))["syscalls"]
    expect(rules).to contain_exactly(
      {"names" => ["socket"], "action" => "SCMP_ACT_ERRNO",
       "args" => [{"index" => 0, "value" => 0xffffffff, "valueTwo" => 40, "op" => "SCMP_CMP_MASKED_EQ"}]},
      {"names" => ["io_uring_setup"], "action" => "SCMP_ACT_ERRNO"}
    )
  end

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

    it "runs main's own copy when a replace ref stands in for main" do
      git("checkout", "-q", "-b", "pr")
      shadow_main
      git("update-ref", "refs/replace/#{git("rev-parse", "main")}", "origin/main^{commit}")
      git("tag", "-d", "origin/main")
      git("checkout", "-q", "main")
      [%w[bin/ci secrets], %w[script/review/linux true]].each do |command|
        _, err, status = run_tool(*command)
        expect(status).to be_success, err
      end
      write("one.rb", {command: "true", mutations: [{name: "a", file: "lib/a.rb", from: "true", to: "x"}]}.inspect)
      out, err, = run_tool("ruby", "script/review/mutate", "#{@dir}/one.rb")
      expect(out).to include("SURVIVED"), err
      expect(File).not_to exist("#{@dir}/ran")
    end

    it "accepts a relative repository, and stops when git cannot answer" do
      _, err, status = run_tool("bin/ci", "--self", "secrets", REANIMATOR_CI_ROOT: ".")
      expect(status).to be_success, err
      %w[--is-shallow-repository --local-env-vars].each do |question|
        write("bin/git", <<~SH, mode: 0o755)
          #!/bin/sh
          case "$*" in *#{question}*) exit 1 ;; esac
          PATH="${PATH#*:}" exec git "$@"
        SH
        _, _, status = run_tool("bin/ci", "--self", "secrets")
        expect(status).not_to be_success, question
      end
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
      expect(created).to all(include("--pids-limit 2048", "--memory 4g", "--memory-swap 4g", "--cpus 4"))
      with_tree = created.grep(%r{:/src:ro})
      expect(with_tree.size).to eq(4) # an install and a job for each Ruby
      expect(with_tree).to all(include("--network none", "-e HTTPS_PROXY= ", "--uid $((100000 + RANDOM"))
      jobs = with_tree.grep(/SCRIPT=/)
      expect(jobs).to all(include("seccomp=")).and all(not_include("unconfined --security-opt seccomp=unconfined"))
      expect(with_tree).to all(include("timeout -s KILL 1800", "seccomp="))
      expect(jobs).to all(match(%r{reanimator-ci-run-\S+:/installed:ro }))
      expect_no_vsock
    end

    it "fails when a Ruby fails, and has the secret scan fail on a finding" do
      out, _, status = run_tool("bin/ci", "--self", "test", FAKE_STATUS: "1")
      expect([status.exitstatus, out.lines.last]).to match([1, /\Abin\/ci: FAILED .*: test$/])
      run_tool("bin/ci", "--self", "secrets")
      expect(calls(/trufflehog:/).grep(/\Acreate /)).to contain_exactly(include("--results=verified,unknown --fail "))
    end

    it "leaves no control character by removing another" do
      out, = run_tool("bin/ci", "--self", "secrets", FAKE_OUTPUT: '\302\001\2338m \302\302\233\2338m\n')
      expect(out.b).not_to match(/\xc2[\x80-\x9f]/n)
    end

    it "says on the last line that the host was exposed, passed or failed" do
      %w[0 1].each do |status|
        out, = run_tool("bin/ci", "--self", "--online-install", "steward", FAKE_STATUS: status)
        expect(out.lines.last).to match(/\Abin\/ci: (all jobs passed|FAILED).*with --online-install: /)
      end
    end

    it "refuses a tree it cannot merge, and a job it does not know" do
      git("checkout", "-q", "-b", "topic")
      write("repo/lib/a.rb", "topic\n")
      commit("topic work")
      git("checkout", "-q", "main")
      write("repo/lib/a.rb", "main\n")
      commit("main moved")
      git("push", "-q", "origin", "main")
      git("checkout", "-q", "topic")
      _, err, status = run_tool("bin/ci", "--self", "secrets")
      expect([status.exitstatus, err]).to match([1, /could not merge/])
      expect(File).not_to exist("#{@dir}/calls")
      _, _, status = run_tool("bin/ci", "--self", "tset")
      expect(status.exitstatus).to eq(64)
    end

    it "cleans up when its output is closed" do
      reader, writer = IO.pipe
      pid = Process.spawn(env("FAKE_BYTES" => "3000000"), "bin/ci", "--self", "secrets",
        chdir: "#{@dir}/repo", out: writer, err: File::NULL)
      writer.close
      reader.readpartial(10)
      reader.close
      _, status = Process.wait2(pid)
      expect(status.exitstatus).to eq(141)
      expect(left_behind).to be_empty
    end

    it "builds the seed from main, and mounts it read-only" do
      git("checkout", "-q", "-b", "topic")
      write("repo/topic", "")
      commit("topic work")
      run_tool("bin/ci", "--self", "steward")
      expect(File.readlines("#{@dir}/seed.files", chomp: true)).to include("lib/a.rb").and not_include("topic")
      installs = calls(%r{\Acreate .*:/src:ro}).grep(/OFFLINE=/)
      expect(installs).to contain_exactly(match(%r{ reanimator-ci-seed-\S+:/seed:ro }))
    end

    it "stops keeping output at its limit" do
      out, = run_tool("bin/ci", "--self", "secrets", FAKE_BYTES: "21000000")
      expect(out.bytesize).to be_between(19_000_000, 20_200_000)
      expect(out.lines.last(2)).to match([/too much output/, /all jobs passed/])
    end

    it "marks and cleans what git prints about the tree" do
      write("repo/.gitattributes", "x \e[2K\e[1Gbin/ci:\n")
      commit("forged")
      out, err, = run_tool("bin/ci", "--self", "secrets")
      expect(out + err).to include("[2K[1Gbin/ci: is not a valid attribute name")
      expect(out + err).not_to include("\e")
      expect((out + err).lines.grep(/valid attribute/)).to all(start_with("  | "))
    end

    it "refuses a shallow clone, and follows main in a clone of another branch" do
      capture("git", "clone", "-q", "--depth", "1", "file://#{@dir}/origin.git", "#{@dir}/shallow")
      _, err, status = run_tool("bin/ci", "--self", "secrets", REANIMATOR_CI_ROOT: "#{@dir}/shallow")
      expect([status.exitstatus, err]).to match([1, /shallow clone/])

      git("config", "remote.origin.fetch", "+refs/heads/topic:refs/remotes/origin/topic")
      write("repo/ahead", "")
      commit("main moved")
      git("push", "-q", "origin", "main")
      git("update-ref", "refs/remotes/origin/main", "HEAD~1")
      git("reset", "-q", "--hard", "HEAD~1")
      run_tool("bin/ci", "--self", "secrets")
      expect(File.read("#{@dir}/tree.log")).to include("main moved")
    end

    it "runs no hook from the user's git template" do
      write("template/hooks/post-checkout", "#!/bin/sh\ntouch #{@dir}/ran\n", mode: 0o755)
      run_tool("bin/ci", "--self", "secrets", GIT_TEMPLATE_DIR: "#{@dir}/template")
      expect(File).not_to exist("#{@dir}/ran")
    end

    it "removes the trusted copy when interrupted while it fetches" do
      write("repo/bin/ci", "#{File.read("#{@dir}/repo/bin/ci")}\n# edited\n", mode: 0o755)
      write("bin/git", <<~SH, mode: 0o755)
        #!/bin/sh
        case "$*" in *" fetch "*) echo >>#{@dir}/fetches; [ "$(wc -l <#{@dir}/fetches)" -lt 2 ] || sleep 2 ;; esac
        PATH="${PATH#*:}" exec git "$@"
      SH
      pid = Process.spawn(env, "bin/ci", "secrets", chdir: "#{@dir}/repo", out: File::NULL, err: File::NULL, pgroup: true)
      Timeout.timeout(20) { sleep 0.05 until File.exist?("#{@dir}/fetches") && File.size("#{@dir}/fetches") > 1 }
      Process.kill("INT", -pid)
      _, status = Process.wait2(pid)
      expect(status.exitstatus).to eq(130)
      expect(left_behind).to be_empty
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
      steps = calls(/\A(exec|restart|network disconnect) /).map { |call| call[/\A(?:network|restart)|the-command|SECRETS=|ONLINE=/] }
      expect(steps).to eq(["ONLINE=", "restart", "network", "SECRETS=", "the-command"])
      expect(calls(/\Acreate /)).to contain_exactly(match(%r{ /usr/bin/sleep infinity }))
    end

    it "runs only the system's programs as root once the tree has run" do
      run_tool("script/review/linux", "--self", "true")
      expect(calls(/SECRETS=/)).to contain_exactly(include("-e PATH=/usr/sbin:/usr/bin:/sbin:/bin", " /bin/bash -c "))
    end

    it "takes the container off the network before the tree's setup, when only packages needed it" do
      run_tool("script/review/linux", "--self", "--packages", "socat", "true")
      steps = calls(/\A(exec|network disconnect) /).map { |call| call[/\Anetwork|PACKAGES=|ONLINE=/] }
      expect(steps.first(3)).to eq(["PACKAGES=", "network", "ONLINE="])
    end

    it "does not run the command when it cannot tell whether the container is offline" do
      _, err, status = run_tool("script/review/linux", "--self", "--online-setup", "the-command", INSPECT_FAILS: "1")
      expect([status.exitstatus, err]).to match([125, /which networks/])
      expect(calls(/the-command/)).to be_empty
    end

    it "gives the container its marker, a user of its own and no vsock" do
      run_tool("script/review/linux", "--self", "true")
      expect(calls(/ONLINE=/)).to contain_exactly(include("touch /etc/reanimator-review-sandbox", "--uid $((100000 + RANDOM"))
      expect_no_vsock
    end

    it "refuses what it cannot copy faithfully, and an empty command" do
      _, _, status = run_tool("script/review/linux", "--self", " ")
      expect(status.exitstatus).to eq(64)

      write("repo/x:lib/a.rb", "OTHER")
      commit("drive letter")
      _, err, status = run_tool("script/review/linux", "--self", "true")
      expect([status.exitstatus, err]).to match([125, /drive letter/])

      write("broken/.git/HEAD", "garbage")
      write("broken/sub/.env", "SECRET")
      %w[broken broken/sub].each do |src|
        _, err, status = run_tool("script/review/linux", "--self", "--src", "#{@dir}/#{src}", "true")
        expect([status.exitstatus, err]).to match([125, /git cannot read the work tree/])
      end
    end

    it "says so when it cannot remove its container" do
      _, err, = run_tool("script/review/linux", "--self", "--name", "stuck", "true", RM_FAILS: "1")
      expect(err).to include("could not remove the container stuck")
    end

    it "leaves a container of the same name alone" do
      write("containers/theirs", "")
      _, _, status = run_tool("script/review/linux", "--self", "--name", "theirs", "true", NAME_TAKEN: "1")
      expect(status.exitstatus).to eq(64)
      _, _, status = run_tool("script/review/linux", "--self", "--name", "theirs", "true", CREATE_FAILS: "1")
      expect(status.exitstatus).to eq(125)
      expect(File).to exist("#{@dir}/containers/theirs")
    end

    it "mounts the seed read-only, and forwards neither a proxy nor a bare variable" do
      run_tool("script/review/linux", "--self", "true", SEED_LABEL: "3.4")
      expect(calls(/\Acreate /)).to contain_exactly(include(" -e HTTPS_PROXY= ", ":/seed:ro ", "seccomp="))
      _, err, status = run_tool("script/review/linux", "--self", "--env", "HOME", "true")
      expect([status.exitstatus, err]).to match([64, /NAME=VALUE/])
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

    it "judges nothing when the unmutated tree fails, and tells a timeout from a kill" do
      out, err, status = mutate("echo '9 examples, 1 failure'; echo 'rspec ./spec/a_spec.rb:3'; exit 1", flags: %w[--self])
      expect([status.exitstatus, out, err]).to match([1, "", /fails on the unmutated tree/])

      out, _, status = mutate("echo '9 examples, 1 failure'; echo 'rspec ./spec/a_spec.rb:3'; sleep 5; exit 1", "--timeout", "1")
      expect([status.exitstatus, out]).to match([1, /TIMEOUT after 1s/])
    end

    it "says which mutations did not apply, and why" do
      write("repo/twice.rb", "a a")
      write("repo/overlap.rb", "end\nend\nend\n")
      File.symlink("lib/a.rb", "#{@dir}/repo/link.rb")
      write("outside/a.rb", "true")
      File.symlink("#{@dir}/outside", "#{@dir}/repo/dir")
      commit("shapes")
      files = {"twice.rb" => "a", "overlap.rb" => "end\nend\n", "lib/a.rb" => "absent", "link.rb" => "true", "dir/a.rb" => "true", "none.rb" => "true"}
      write("shapes.rb", {command: "true", mutations: files.map { |file, from| {name: file, file: file, from: from, to: "z"} }}.inspect)
      out, _, status = run_tool("ruby", "script/review/mutate", "#{@dir}/shapes.rb", "--self", "--skip-baseline")
      expect(out).to include("occurs 2 times", "not found in lib/a.rb", "link.rb is a symbolic link",
        "dir/a.rb resolves outside the copy", "no such file none.rb", "occurs 2 times in overlap.rb", "6 did not apply")
      expect(status.exitstatus).to eq(1)
    end

    it "refuses a plan that repeats a name, changes nothing or has no command" do
      one = {name: "a", file: "lib/a.rb", from: "true", to: "false"}
      {/more than one mutation a/ => {command: "true", mutations: [one, one]},
       /changes nothing/ => {command: "true", mutations: [one.merge(to: "true")]},
       /command is empty/ => {command: " ", mutations: [one]}}.each do |message, plan|
        write("refused.rb", plan.inspect)
        _, err, status = run_tool("ruby", "script/review/mutate", "#{@dir}/refused.rb", "--self")
        expect([status.exitstatus, err]).to match([2, message])
      end
    end

    it "refuses harness options it cannot split" do
      _, err, status = mutate("true", "--linux", "--linux-args", "'")
      expect([status.exitstatus, err]).to match([2, /--linux-args: /])
    end

    it "does not take a checkout for its own temporary copy" do
      capture("git", "clone", "-q", "#{@dir}/origin.git", "#{@dir}/reanimator-review-main.2")
      Open3.capture3(env, "ruby", "#{@dir}/reanimator-review-main.2/script/review/mutate", "none.yml")
      expect(File).to exist("#{@dir}/reanimator-review-main.2/lib/a.rb")
    end

    it "pins one seed for the session, and removes the container it named" do
      write("bin/git", <<~SH, mode: 0o755)
        #!/bin/sh
        case "$*" in *" fetch "*) echo >>#{@dir}/fetches ;; esac
        PATH="${PATH#*:}" exec git "$@"
      SH
      mutate("true", "--linux", flags: %w[--self])
      created = calls(/\Acreate /).map { |call| call[/--name (\S+)/, 1] }
      expect(created.size).to eq(2)
      expect(created).to all(start_with("reanimator-mutate-"))
      created.each { |name| expect(calls(/\Arm -f #{name} /).size).to eq(2) } # by linux, and again by mutate
      expect(calls(/\Avolume inspect/).map { |call| call[/seed-3.4-\S+/] }.uniq.size).to eq(1)
      expect(File.read("#{@dir}/fetches").lines.size).to eq(1)
    end

    it "names the tree it judges, and refuses an empty one" do
      _, err, = mutate("true")
      expect(err).to include("the source tree is #{@dir}/repo.")
      _, err, status = mutate("true", "--src", "")
      expect([status.exitstatus, err]).to match([2, /--src is empty/])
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

    it "trusts nothing, like linux, when main was never fetched and a tag has its full name" do
      shadow_main
      git("tag", "refs/remotes/origin/main", "origin/main")
      git("update-ref", "-d", "refs/remotes/origin/main")
      FileUtils.rm_rf("#{@dir}/origin.git")
      _, err, status = mutate("true", flags: %w[--skip-baseline])
      expect([status.exitstatus, err]).to match([1, /origin\/main has no script\/review\/mutate to trust/])
      _, err, status = run_tool("script/review/linux", "true")
      expect([status.exitstatus, err]).to match([125, /origin\/main has no script\/review\/linux to trust/])
      expect(File).not_to exist("#{@dir}/ran")
    end

    it "takes no directory called origin for the remote, and nor do linux and bin/ci" do
      shadow_main
      capture("git", "clone", "-q", "--bare", "#{@dir}/repo", "#{@dir}/repo/origin")
      capture("git", "-C", "#{@dir}/repo/origin", "update-ref", "refs/heads/main", "refs/tags/origin/main")
      git("remote", "remove", "origin")
      _, err, status = mutate("true", flags: %w[--skip-baseline])
      expect([status.exitstatus, err]).to match([1, /no remote called origin/])
      _, err, status = run_tool("script/review/linux", "true")
      expect([status.exitstatus, err]).to match([125, /no remote called origin/])
      _, err, status = run_tool("bin/ci", "secrets")
      expect([status.exitstatus, err]).to match([1, /could not fetch origin\/main/])
      expect(File).not_to exist("#{@dir}/ran")
    end

    # The two redirecting variables git's own list lacks: one changes what a
    # fetch brings in, the other where refs are read when it fails.
    it "is not led to another main by a namespace or a ref backend, and nor are linux and bin/ci" do
      write("one.rb", {command: "true", mutations: [{name: "a", file: "lib/a.rb", from: "true", to: "x"}]}.inspect)
      shadow_main
      hostile = git("rev-parse", "refs/tags/origin/main^{commit}")
      git("push", "-q", "origin", "#{hostile}:refs/namespaces/x/refs/heads/main")
      git("tag", "-d", "origin/main")
      tools = [["ruby", "script/review/mutate", "#{@dir}/one.rb"], %w[script/review/linux true], %w[bin/ci secrets]]
      tools.each do |command| # each by itself, since the next would put it right
        run_tool(*command, GIT_NAMESPACE: "x")
        expect(git("rev-parse", "refs/remotes/origin/main")).not_to eq(hostile), command.join(" ")
      end

      capture("git", "clone", "-q", "#{@dir}/repo", "#{@dir}/other")
      capture("git", "-C", "#{@dir}/other", "update-ref", "refs/remotes/origin/main", hostile)
      FileUtils.rm_rf("#{@dir}/origin.git")
      tools.first(2).each do |command|
        _, err, = run_tool(*command, GIT_REFERENCE_BACKEND: "files://#{@dir}/other/.git")
        expect(err).to match(/running origin\/main's copy\.$/)
      end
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
      out, err, = mutate("true", "--linux", flags: %w[--skip-baseline])
      expect(out).to include("SURVIVED") # main's linux knew which checkout to trust
      expect(err).to include("this checkout's copy differs from origin/main's")
      expect(File).not_to exist("#{@dir}/ran")
      expect(left_behind).to be_empty
    end
  end
end
