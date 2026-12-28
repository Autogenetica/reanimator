# frozen_string_literal: true

require "shellwords"

# ADR-010 decision 2: on an Apple-silicon Mac with macOS 26 or later, each
# check runs in a Linux VM of its own through Apple's `container`, sharing
# only its disposable copy. Reanimator never installs, starts or pulls; it
# probes, proves and otherwise refuses.
RSpec.describe Reanimator::Confinement::AppleContainer do
  let(:cli) { "/usr/local/bin/container" }
  let(:backend) { described_class.new("3.3", cli: cli) }
  let(:workspace) { make_repo(files: {"Gemfile" => "", "config/master.key" => "secret", "cache/token" => "secret"}) }
  let(:limits) { Reanimator::ResourceLimits.new(cpu_seconds: 60, memory_mb: 2048, processes: 64, open_files: 256) }

  def result(output, success: true) = Reanimator::BoundedCommand::Result.new(success: success, output: output)

  def launch(net: true, secrets: Reanimator::Secrets.none, env: {"PATH" => "/opt/homebrew/bin", "HOME" => "/Users/u", "LANG" => "C"})
    backend.launch(workspace: workspace, env: env, secrets: secrets, limits: limits, net: net, nonce: "n0nce",
      host: {"HOME" => "/Users/u"}, name: "reanimator-spec")
  end

  # The argv of `container run` within the prefix.
  def run_argv(**plan) = launch(**plan).prefix.drop_while { |arg| arg != cli }.drop(1).drop_while { |arg| arg != cli }

  def pairs(argv, flag) = argv.each_cons(2).select { |name, _| name == flag }.map(&:last)

  describe "#launch" do
    it "runs the pinned image, removed once it stops, by digest" do
      argv = run_argv

      expect(argv.first(3)).to eq([cli, "run", "--rm"])
      expect(argv).to include("docker.io/library/ruby@#{described_class::IMAGES.fetch("3.3")}")
      expect(described_class::IMAGES.values).to all(match(/\Asha256:\h{64}\z/))
    end

    it "shares only the disposable copy, with a read-only root and private scratch space" do
      argv = run_argv

      expect(argv).to include("--read-only")
      expect(pairs(argv, "--mount")).to eq([
        "type=tmpfs,target=/tmp,size=1024m", "type=tmpfs,target=/var/tmp,size=256m",
        "type=tmpfs,target=/home/reanimator,size=256m",
        "type=bind,source=#{File.realpath(workspace)},target=#{File.realpath(workspace)}"
      ])
      expect(argv).not_to include("-v", "--volume", "--ssh", "--publish-socket", "--rosetta", "--virtualization")
    end

    it "runs the check as the invoking user with no capabilities, no terminal and its own init" do
      argv = run_argv

      expect(pairs(argv, "--cap-drop")).to eq(["ALL"])
      expect(pairs(argv, "--uid")).to eq([Process.uid.to_s])
      expect(pairs(argv, "--gid")).to eq([Process.gid.to_s])
      expect(argv).not_to include("-t", "--tty", "--cap-add")
      expect(pairs(argv, "--entrypoint")).to eq(["/bin/sh"])
    end

    it "gives the VM no network when egress is denied, and the container network otherwise" do
      expect(run_argv(net: true).each_cons(3).to_a).to include(%w[--network none --no-dns])
      expect(run_argv(net: false)).not_to include("--network")
    end

    it "sizes the VM and each process from the limits" do
      argv = run_argv

      expect(pairs(argv, "--memory")).to eq(["2048M"])
      expect(pairs(argv, "--cpus")).to eq(["4"])
      expect(pairs(argv, "--ulimit")).to eq(["cpu=60:65", "nofile=256:256", "nproc=64:64"])
    end

    it "passes only allowlisted variables that hold no host path, and a home of the VM's own" do
      env = pairs(run_argv, "--env")

      expect(env).to contain_exactly("LANG=C.UTF-8", "HOME=/home/reanimator")
    end

    # Contract as attacker: dropping HOME takes it from the check, and never
    # gives the check the host's.
    it "gives no home at all when the contract drops HOME" do
      env = pairs(run_argv(env: {"CI" => "1"}), "--env")

      expect(env).to contain_exactly("CI=1", "LANG=C.UTF-8")
    end

    # Review of #34, round 2: a Mac's en_US.UTF-8 is not in the image, and
    # Ruby then read UTF-8 files as US-ASCII: correct code failed.
    it "gives the check the image's UTF-8 locale, never the host's" do
      env = pairs(run_argv(env: {"LANG" => "en_US.UTF-8", "LC_ALL" => "en_US.UTF-8", "LC_CTYPE" => "UTF-8", "LANGUAGE" => "en"}), "--env")

      expect(env).to eq(["LANG=C.UTF-8"])
    end

    it "masks declared secrets inside the copy; everything else of the host is never shared" do
      secrets = Reanimator::Secrets.new(paths: [File.join(workspace, "config/master.key"), File.join(workspace, "cache"),
        "~/.aws", "/etc/hosts"])

      expect(pairs(run_argv(secrets: secrets), "--masked-path"))
        .to contain_exactly(File.join(File.realpath(workspace), "config/master.key"), File.join(File.realpath(workspace), "cache"))
    end

    # ADR-010 item 25, as on Linux.
    it "stands the copy at the checkout's path, and runs the check there" do
      checkout = File.realpath(make_repo)
      plan = backend.launch(workspace: workspace, origin: checkout, env: {}, secrets: Reanimator::Secrets.none, limits: limits, net: true, nonce: "n")

      expect(pairs(plan.prefix, "--mount").last).to eq("type=bind,source=#{File.realpath(workspace)},target=#{checkout}")
      expect(pairs(plan.prefix, "--workdir")).to eq([checkout])
      expect(backend.reaches?("/usr/bin/env", checkout, secrets: Reanimator::Secrets.none)).to be(false)
    end

    it "starts `container` with nothing of Reanimator's environment" do
      expect(launch.env).to eq("PATH" => "/usr/bin:/bin:/usr/sbin:/sbin")
    end

    it "hands the started line to the VM on the CLI's input, never in the VM's argv" do
      prefix = launch.prefix
      vm = prefix.drop_while { |arg| arg != "--entrypoint" }

      expect(prefix).to include(Reanimator::Confinement.started_line("n0nce"))
      expect(vm.join(" ")).not_to include("n0nce")
      expect(run_argv).to include("--interactive")
    end

    it "names the container without the nonce, and tears down that container" do
      plan = launch
      allow(backend).to receive(:query).and_return(result("", success: false))
      allow(backend).to receive(:query).with(cli, "inspect", "reanimator-spec").and_return(result("Error: container not found: reanimator-spec\n", success: false))

      expect(plan.teardown.call).to be(true)
      expect(backend).to have_received(:query).with(cli, "kill", "reanimator-spec")
      expect(backend).to have_received(:query).with(cli, "delete", "--force", "reanimator-spec")
    end

    it "says a container that is still there after teardown was not removed" do
      allow(backend).to receive(:query).and_return(result("[]"))

      expect(launch.teardown.call).to be(false)
    end

    # Review of #34, round 3: a service that did not answer was read as
    # saying that the container was gone.
    it "does not take a service that fails to answer for a container that is gone" do
      silent = Reanimator::BoundedCommand::Result.new(success: false, output: "not found: reanimator-spec", timed_out: true)
      [result("Error: XPC connection error", success: false), result("Error: container not found: another", success: false), silent].each do |answer|
        allow(backend).to receive(:query).and_return(answer)
        expect(launch.teardown.call).to be(false), answer.output
      end
    end
  end

  describe "#unsupported" do
    it "will not run a check that runs through the bundle, since it cannot install gems yet" do
      expect(backend.unsupported("bundle exec rake spec", workspace: workspace, secrets: Reanimator::Secrets.none))
        .to include("cannot install gems yet (ADR-010 decision 7)")
    end

    it "runs a check that needs no gems" do
      %w[gem\ build\ *.gemspec ruby\ -c\ lib/x.rb bin/smoke make\ test].each do |command|
        expect(backend.unsupported(command, workspace: workspace, secrets: Reanimator::Secrets.none)).to be_nil
      end
      expect(backend.unsupported("bundle exec rake", workspace: make_repo, secrets: Reanimator::Secrets.none)).to be_nil
    end

    it "refuses a declared secret that holds the workspace, rather than sharing it" do
      secrets = Reanimator::Secrets.new(paths: [File.dirname(File.realpath(workspace))])

      expect(backend.unsupported("true", workspace: workspace, secrets: secrets)).to include("holds the check's workspace")
    end
  end

  describe "where the checkout may stand" do
    def refusal(origin) = backend.unsupported("true", workspace: workspace, origin: origin, secrets: Reanimator::Secrets.none)

    it "refuses a path the VM's own system is at, or one --mount cannot take" do
      ["/", "/usr", "/etc/app", "/proc/x"].each { |path| expect(refusal(path)).to match(/own system|cannot take/), path }
      ["/work/a,b", "/work/a=b"].each { |path| expect(refusal(path)).to include("holds a comma or an equals sign") }
      ["/Users/u/app", "/tmp/app", "/private/tmp/app", "/work", "/usr/local/src/app"].each { |path| expect(refusal(path)).to be_nil, path }
    end
  end

  # Review of #34, round 1: `container` was found through PATH, where a
  # relative entry leads into the repository.
  it "finds container in a root-owned system directory, never through PATH" do
    fake = make_repo(files: {"container" => "#!/bin/sh\n"})
    File.chmod(0o755, "#{fake}/container")
    stub_const("ENV", ENV.to_h.merge("PATH" => "#{fake}:#{ENV["PATH"]}"))
    found = described_class.new("3.3").cli

    expect(found).to eq(Reanimator::SystemTools.path("container"))
    expect(found.to_s).not_to start_with(fake)
  end

  # Review of #34, round 5: a check put a link named Gemfile in the copy, and
  # whether the next one ran said if what it led to was there.
  it "asks the checkout, not the copy, whether there is a bundle, and follows no link out of it" do
    ask = ->(origin) { backend.unsupported("rake", workspace: workspace, origin: origin, secrets: Reanimator::Secrets.none) }
    plain, linked = make_repo, make_repo
    File.symlink("/etc/hosts", "#{linked}/Gemfile")

    expect([ask.call(plain), ask.call(linked)]).to eq([nil, nil]) # though the copy has a Gemfile
    expect(ask.call(make_repo(files: {"Gemfile" => ""}))).to include("repository's bundle")
  end

  it "asks the service with nothing of Reanimator's environment" do
    allow(Reanimator::BoundedCommand).to receive(:run).and_return(result(""))
    backend.query(cli, "inspect", "x")
    expect(Reanimator::BoundedCommand).to have_received(:run).with(anything, hash_including(env: described_class::CLI_ENV))
  end

  describe "#unmet" do
    it "reads a check that could not load its gems as unproven, naming why" do
      expect(backend.unmet(result("Bundler::GemNotFound: Could not find rake-13.0", success: false)))
        .to include("no gems installed")
      expect(backend.unmet(result("1 example, 1 failure", success: false))).to be_nil
      ["Could not reach host index.rubygems.org.", "Errno::EROFS: Read-only file system @ dir_s_mkdir - /usr/local/bundle/cache"].each do |said|
        expect(backend.unmet(result(said, success: false))).to include("no gems installed"), said
      end
      ["whoami: cannot find name for user ID #{Process.uid}", "test.rb:2:in 'Etc.getpwuid': can't find user for #{Process.uid} (ArgumentError)"].each do |said|
        expect(backend.unmet(result(said, success: false))).to include("has none in the virtual machine"), said
      end
      ["Your Ruby version is 3.3.14, but your Gemfile specified 3.3.5 (Bundler::RubyVersionMismatch)", "make: node: No such file or directory",
        "make: *** [Makefile:2: test] Error 127", "sh: 1: bin/tool: Exec format error"].each do |said|
        expect(backend.unmet(result(said, success: false))).to include("could not find the code or the program"), said
      end
      expect(backend.unmet(result("KeyError: 'getpwuid(): uid not found: #{Process.uid}'", success: false))).to include("has none in the virtual machine")
      expect(backend.unmet(result("make: *** [Makefile:2: test] Error 1", success: false))).to be_nil
      expect(backend.unmet(result("user nobody-we-know doesn't exist", success: false))).to be_nil
      absent = Reanimator::BoundedCommand::Result.new(success: false, output: "sh: 1: node: not found", exit_code: 127)
      expect(backend.unmet(absent)).to include("could not find the code or the program")
    end
  end

  it "takes a check that ended as if by a signal for a lost VM, unless the VM said how it ended" do
    ended = ->(code, output, signal = nil) { backend.lost(Reanimator::BoundedCommand::Result.new(success: false, exit_code: code, output: output, signal: signal)) }

    expect(ended.call(137, "working")).to include("was lost while it ran")
    expect(ended.call(nil, "working", "KILL")).to include("was lost while it ran")
    expect(ended.call(137, "working\n#{described_class::ENDED} 137\n")).to be_nil
    expect(ended.call(137, "x#{Reanimator::BoundedCommand::TRUNCATED}")).to include("too much to tell")
    expect(ended.call(1, "1 failure")).to be_nil
    expect(ended.call(1, "write error: No space left on device")).to include("seems to have run out of space")
  end

  it "says the check ran on Linux arm64 in a VM of its own, not on macOS" do
    expect(backend.description).to include("ran on Linux arm64 in a virtual machine of its own").and include("not on macOS")
      .and include("ruby:3.3, docker.io/library/ruby@sha256:")
  end

  it "states the limits per check and per process as they hold in the VM" do
    expect(backend.describe_limits(limits)).to eq("limits per check (its VM) 4 CPUs, 2048 MiB of memory for its " \
      "processes and its /tmp (half of it at most), /var/tmp and home (an eighth each) together, 64 processes; per process 60s CPU, 256 open files; " \
      "not limited: disk in the workspace, and in the log `container` keeps of its output while it runs")
  end

  describe "#precondition" do
    def answers(map)
      allow(backend).to receive(:query) do |*argv|
        key = map.keys.find { |k| argv.last(k.size) == k }
        value = map.fetch(key) { raise "unexpected #{argv.inspect}" }
        value.is_a?(Reanimator::BoundedCommand::Result) ? value : result(value)
      end
    end

    let(:ready) do
      {%w[-n hw.optional.arm64] => "1\n", %w[-productVersion] => "27.0.1\n", %w[--version] => "container CLI version 1.8.0 (build: release)\n",
       %w[system status] => "FIELD VALUE\nstatus              running\n",
       ["image", "inspect", backend.image] => JSON.generate([{"configuration" => {"descriptor" => {"digest" => described_class::IMAGES["3.3"]}},
                                                              "variants" => [{"platform" => {"architecture" => "arm64"}}]}])}
    end

    it "holds on a ready Mac" do
      answers(ready)
      expect(backend.precondition).to be_nil
    end

    it "refuses an Intel Mac, an older macOS, an old container and stopped services, each by name" do
      answers(ready.merge(%w[-n hw.optional.arm64] => "0\n"))
      expect(backend.precondition).to eq("Apple container needs Apple silicon")

      answers(ready.merge(%w[-productVersion] => "15.4\n"))
      expect(backend.precondition).to eq("Apple container needs macOS 26 or later (this is macOS 15.4)")

      answers(ready.merge(%w[--version] => "container CLI version 1.7.1\n"))
      expect(backend.precondition).to include("container 1.7.1 is older than 1.8.0")

      answers(ready.merge(%w[system status] => result("Error: XPC connection error", success: false)))
      expect(backend.precondition).to include("services are not running").and include("container system start")
    end

    it "refuses when container is not installed" do
      answers(ready)
      bare = described_class.new("3.3")
      allow(bare).to receive(:cli).and_return(nil)
      allow(bare).to receive(:query) { |*argv| backend.query(*argv) }

      expect(bare.precondition).to start_with("Apple's `container` is not installed (not found in a root-owned system directory")
    end

    it "names the exact pull command when the pinned image is absent, and never pulls" do
      answers(ready.merge(["image", "inspect", backend.image] => result("Error: image not found", success: false)))

      expect(backend.precondition).to eq("the pinned image for Ruby 3.3 is not present; pull it with " \
        "`container image pull docker.io/library/ruby@#{described_class::IMAGES["3.3"]}`")
    end

    it "does not take another image under the pinned name for the pinned one" do
      answers(ready.merge(["image", "inspect", backend.image] => JSON.generate([{"configuration" => {"descriptor" => {"digest" => "sha256:#{"0" * 64}"}},
                                                                                 "variants" => [{"platform" => {"architecture" => "arm64"}}]}])))

      expect(backend.precondition).to include("is not present")
    end

    it "refuses without a Ruby floor, or one no image is pinned for" do
      answers(ready)
      expect(described_class.new(nil, cli: cli).tap { |b| allow(b).to receive(:query) { |*a| backend.query(*a) } }.precondition)
        .to start_with("no Ruby floor could be read from the repository")
      expect(described_class.new("2.7", cli: cli).tap { |b| allow(b).to receive(:query) { |*a| backend.query(*a) } }.precondition)
        .to eq("no image is pinned for Ruby 2.7 (pinned: 3.2, 3.3, 3.4, 4.0)")
    end
  end

  it "holds Ctrl-C off until the container is confirmed gone" do
    asked = []
    allow(backend).to receive(:query) do |*argv|
      asked << argv[1]
      sleep 0.2
      result("not found: reanimator-spec", success: false)
    end
    caller = Thread.new { backend.teardown("reanimator-spec") }
    caller.report_on_exception = false
    sleep 0.1
    caller.raise(Interrupt)

    expect { caller.join }.to raise_error(Interrupt)
    expect(asked).to eq(%w[kill delete inspect])
  end

  it "is not a backend off macOS" do
    skip "on macOS" if RUBY_PLATFORM.include?("darwin")

    expect(backend.here?).to be(false)
    expect(backend.unproven(net: false)).to include("runs only on macOS")
  end

  # Needs an Apple-silicon Mac with macOS 26+, `container` running and
  # alpine:latest already present (these specs never pull). The production
  # image is the pinned ruby one; alpine stands in so the properties can be
  # proven without it. Elsewhere they show as pending.
  describe "real confinement" do
    let(:image) { "docker.io/library/alpine:latest" }
    let(:real) { described_class.new("3.3", image: image) }
    let(:workspace) { make_repo(files: {"secret.key" => "token"}) }

    before do
      skip "needs Apple container on macOS 26+ with #{image} present" unless apple_container?
    end

    def apple_container?
      return false unless RUBY_PLATFORM.include?("darwin")

      @apple = described_class.new("3.3", image: "docker.io/library/alpine:latest").precondition.nil? if @apple.nil?
      @apple
    end

    def boundary(net: true, limits: Reanimator::ResourceLimits.default, secrets: Reanimator::Secrets.none)
      decision = Reanimator::Confinement::Decision.new(mode: :confined, backend: real, reason: real.description,
        required: "strict posture")
      egress = net ? Reanimator::EgressControl.denied_by(real) : Reanimator::EgressControl.unrestricted("open")
      Reanimator::ExecutionBoundary.new(egress: egress, confinement: decision, secrets: secrets, limits: limits)
    end

    def confined(command, timeout: 30, **options) = boundary(**options).run(command, workspace: workspace, origin: workspace, timeout: timeout)

    # The containers this example started that still exist; other runs on
    # this Mac may have their own.
    def left_behind = JSON.parse(`#{real.cli} ls -a --format json`).map { |entry| entry.dig("configuration", "id") } & started

    def started = @started ||= []

    before do
      next unless apple_container?

      allow(real).to receive(:launch).and_wrap_original do |original, **plan|
        name = "reanimator-spec-#{SecureRandom.hex(6)}"
        started << name
        original.call(**plan, name: name)
      end
    end

    it "proves every property before it is trusted" do
      expect(real.unproven(net: true)).to be_nil
      expect(real.unproven(net: false)).to be_nil
    end

    it "lets a check write its workspace and nothing outside it" do
      outside = make_repo
      result = confined("touch inside; touch #{outside}/escaped $HOME/planted #{ENV["HOME"]}/reanimator-planted /etc/planted 2>/dev/null; echo done")

      expect(result.output).to include("done")
      expect(File.exist?(File.join(workspace, "inside"))).to be(true)
      expect(Dir.children(outside)).to be_empty
      expect(File.exist?(File.join(ENV["HOME"], "reanimator-planted"))).to be(false)
    end

    it "shows the check nothing of the user's home or Reanimator's environment" do
      ENV["REANIMATOR_SPEC_TOKEN"] = "spec-token-#{SecureRandom.hex(4)}"
      result = confined(%(ls #{ENV["HOME"]} 2>&1; cat /proc/[0-9]*/environ 2>/dev/null | tr '\\0' '\\n'; env; echo end))

      expect(result.output).to include("end").and include("No such file or directory")
      expect(result.output).not_to include(ENV["REANIMATOR_SPEC_TOKEN"])
    ensure
      ENV.delete("REANIMATOR_SPEC_TOKEN")
    end

    it "hides a declared secret inside the copy" do
      secrets = Reanimator::Secrets.new(paths: [File.join(workspace, "secret.key")])

      expect(confined("cat secret.key; echo end", secrets: secrets).output).not_to include("token")
    end

    it "leaves nothing running once the check ends, and no container behind" do
      result = confined("(sleep 1; touch late) >/dev/null 2>&1 & echo started-bg")
      sleep 2

      expect(result.output).to include("started-bg")
      expect(File.exist?(File.join(workspace, "late"))).to be(false)
      expect(left_behind).to be_empty
    end

    it "gives the check no terminal" do
      result = confined("(: </dev/tty) 2>/dev/null && echo TTY; ls -A /dev/pts | grep -v ptmx; echo end")

      expect(result.output).to include("end")
      expect(result.output).not_to include("TTY")
    end

    it "denies the network when egress is denied" do
      result = confined("ls /sys/class/net; wget -q -T 3 -O- http://1.1.1.1 >/dev/null 2>&1 && echo REACHED; echo end")

      expect(result.output).to include("lo\nend")
      expect(result.output).not_to include("REACHED")
    end

    it "holds a fork bomb to the process limit, and calls that an error naming the limit" do
      bounded = boundary(limits: Reanimator::ResourceLimits.new(processes: 32))
      result = bounded.run("for i in $(seq 100); do sleep 5 & done; wait", workspace: workspace, origin: workspace, timeout: 30)

      expect(bounded.unproven(result)).to include("process count limit (32 processes per check)")
    end

    it "tells a process limit met in silence" do
      bounded = boundary(limits: Reanimator::ResourceLimits.new(processes: 32))
      result = bounded.run("(for i in $(seq 60); do sleep 2 & done; wait) 2>/dev/null; exit 1", workspace: workspace, origin: workspace, timeout: 30)
      expect(bounded.unproven(result)).to include("process count limit (32 processes per check)")

      result = bounded.run("(for i in $(seq 5); do sleep 1 & done; wait); exit 1", workspace: workspace, origin: workspace, timeout: 30)
      expect(bounded.unproven(result)).to be_nil
    end

    # Review of #34, round 6: each could fill the VM's memory, which stalled or
    # ended it, and the code was blamed for the time that took.
    it "tells scratch space that is full from code that fails, and keeps the VM alive for it" do
      bounded = boundary(limits: Reanimator::ResourceLimits.new(memory_mb: 256))
      fill = "for d in /tmp /var/tmp $HOME; do head -c 300000000 /dev/zero > $d/a; done; echo filled; exit 1"
      result = bounded.run(fill, workspace: workspace, origin: workspace, timeout: 20)

      expect(result).not_to be_timed_out
      expect(result.output).to include("filled")
      expect(bounded.unproven(result)).to include("seems to have run out of space")
    end

    it "holds a memory hog to the VM's memory, and calls that an error naming the limit per check" do
      bounded = boundary(limits: Reanimator::ResourceLimits.new(memory_mb: 256))
      result = bounded.run(%(awk 'BEGIN { s = "x"; while (1) s = s s }'), workspace: workspace, origin: workspace, timeout: 30)

      expect(bounded.unproven(result)).to include("memory limit (256 MiB per check)")
    end

    it "lets the CPU limit end a check with SIGXCPU" do
      bounded = boundary(limits: Reanimator::ResourceLimits.new(cpu_seconds: 1))
      result = bounded.run("exec sh -c 'while :; do :; done'", workspace: workspace, origin: workspace, timeout: 30)

      expect(result.exit_code).to eq(152)
      expect(bounded.unproven(result)).to include("CPU time limit")
    end

    it "removes the container of a check that timed out" do
      result = confined("sleep 3; touch late", timeout: 1)
      sleep 3

      expect(result).to be_timed_out
      expect(File.exist?(File.join(workspace, "late"))).to be(false)
      expect(left_behind).to be_empty
    end

    it "removes the container when Reanimator is interrupted" do
      runner = Thread.new { confined("sleep 3; touch late", timeout: 60) }
      sleep 2
      runner.raise(Interrupt)

      expect { runner.join }.to raise_error(Interrupt)
      sleep 2
      expect(File.exist?(File.join(workspace, "late"))).to be(false)
      expect(left_behind).to be_empty
    end

    # Round 3: each of these was graded as the code failing.
    it "says that nothing is known where the VM was lost or never started, or the uid has no name" do
      bounded = boundary
      killer = Thread.new {
        sleep(0.2) until started.any? && real.query(real.cli, "exec", started.last, "true").success?
        sleep 0.5
        real.query(real.cli, "kill", started.last)
      }
      result = bounded.run("sleep 8", workspace: workspace, origin: workspace, timeout: 20)
      killer.join
      expect(bounded.unproven(result)).to include("was lost while it ran")

      result = bounded.run("true", workspace: workspace, origin: workspace, timeout: 0.05)
      expect(bounded.unproven(result)).to include("never started").and include("its time ran out")

      result = bounded.run("whoami", workspace: workspace, origin: workspace, timeout: 20)
      expect(bounded.unproven(result)).to include("has none in the virtual machine").or include("could not find")

      result = bounded.run("kill -KILL $$", workspace: workspace, origin: workspace, timeout: 20)
      expect(result.exit_code).to eq(137)
      expect(bounded.unproven(result)).to be_nil # the check's own doing
      expect(left_behind).to be_empty
    end

    it "keeps watching where the service does not answer, and tears down once it does" do
      name = "reanimator-spec-#{SecureRandom.hex(6)}"
      started << name
      mute = File.join(make_repo, "mute")
      File.write(mute, "#!/bin/sh\n[ \"$1\" = run ] || [ -e #{mute}.speaks ] || { echo 'Error: XPC connection error'; exit 1; }\nexec #{real.cli} \"$@\"\n")
      File.chmod(0o755, mute)
      backend = described_class.new("3.3", image: image, cli: mute)
      plan = backend.launch(workspace: workspace, env: {}, secrets: Reanimator::Secrets.none, limits: Reanimator::ResourceLimits.default, net: true, nonce: "n", name: name)
      Reanimator::BoundedCommand.run("sleep 20", chdir: workspace, timeout: 2, env: plan.env, prefix: plan.prefix)

      expect(plan.teardown.call).to be(false)
      File.write("#{mute}.speaks", "")
      expect(plan.teardown.call).to be(true)
      expect(left_behind).to be_empty
      # The watchdog hears it too, while its program is still there to ask.
      watching = -> { !`ps ax -o command=`.lines.grep(/reanimator-container .*#{name}/).empty? }
      20.times { watching.call ? sleep(0.5) : break }
      expect(watching.call).to be(false)
    end

    it "leaves no watchdog behind a service that never answers" do
      name = "reanimator-spec-#{SecureRandom.hex(6)}"
      started << name
      stub_const("#{described_class}::SUPERVISOR", described_class::SUPERVISOR.gsub("-lt #{described_class::ASKED * 10} ]", "-lt 5 ]").sub("1 2 3 4 5 6 7 8 9 10", "1 2"))
      hung = File.join(make_repo, "hung")
      File.write(hung, "#!/bin/sh\n[ \"$1\" = run ] && exec #{real.cli} \"$@\"\nexec sleep 60\n")
      File.chmod(0o755, hung)
      script = <<~RUBY
        require "reanimator"
        backend = Reanimator::Confinement::AppleContainer.new("3.3", image: #{image.inspect}, cli: #{hung.inspect})
        backend.class.send(:remove_const, :SUPERVISOR)
        backend.class.const_set(:SUPERVISOR, #{described_class::SUPERVISOR.inspect})
        plan = backend.launch(workspace: #{workspace.inspect}, env: {}, secrets: Reanimator::Secrets.none,
          limits: Reanimator::ResourceLimits.default, net: true, nonce: "n", name: #{name.inspect})
        Reanimator::BoundedCommand.run("sleep 30", chdir: #{workspace.inspect}, timeout: 60, env: plan.env, prefix: plan.prefix)
      RUBY
      pid = Process.spawn(RbConfig.ruby, "-I", File.expand_path("../../../lib", __dir__), "-e", script)
      sleep 2.5
      Process.kill(:KILL, pid)
      Process.wait(pid)
      watching = -> { `ps ax -o command=`.lines.any? { |line| line.match?(/reanimator-container .*#{name}/) } }
      30.times { watching.call ? sleep(0.5) : break }

      expect(watching.call).to be(false)
      expect(`ps ax -o command=`).not_to include(hung)
    ensure
      real.teardown(name) if name
    end

    it "tears the VM down when Reanimator is killed outright" do
      script = <<~RUBY
        require "reanimator"
        backend = Reanimator::Confinement::AppleContainer.new("3.3", image: #{image.inspect})
        plan = backend.launch(workspace: #{workspace.inspect}, env: {}, secrets: Reanimator::Secrets.none,
          limits: Reanimator::ResourceLimits.default, net: true, nonce: "n0nce", name: #{(started << "reanimator-spec-#{SecureRandom.hex(6)}").last.inspect})
        Reanimator::BoundedCommand.run("sleep 4; touch late", chdir: #{workspace.inspect}, timeout: 60, env: plan.env,
          prefix: plan.prefix)
      RUBY
      pid = Process.spawn(RbConfig.ruby, "-I", File.expand_path("../../../lib", __dir__), "-e", script)
      sleep 2.5
      Process.kill(:KILL, pid)
      Process.wait(pid)
      sleep 3

      expect(File.exist?(File.join(workspace, "late"))).to be(false)
      expect(left_behind).to be_empty
    end

    # Round 2: a timeout ended the watchdog with the check's group, and a
    # Reanimator killed just then left the VM running.
    it "tears the VM down when Reanimator is killed between ending a check and removing its container" do
      script = <<~RUBY
        require "reanimator"
        backend = Reanimator::Confinement::AppleContainer.new("3.3", image: #{image.inspect})
        plan = backend.launch(workspace: #{workspace.inspect}, env: {}, secrets: Reanimator::Secrets.none,
          limits: Reanimator::ResourceLimits.default, net: true, nonce: "n0nce", name: #{(started << "reanimator-spec-#{SecureRandom.hex(6)}").last.inspect})
        Reanimator::BoundedCommand.singleton_class.prepend(Module.new { def kill_group(pid) = super.tap { Process.kill(:KILL, Process.pid) } })
        Reanimator::BoundedCommand.run("touch up; sleep 7; touch late", chdir: #{workspace.inspect}, timeout: 2, env: plan.env, prefix: plan.prefix)
      RUBY
      pid = Process.spawn(RbConfig.ruby, "-I", File.expand_path("../../../lib", __dir__), "-e", script)
      Process.wait(pid)
      sleep 6

      expect(File.exist?(File.join(workspace, "up"))).to be(true)
      expect(File.exist?(File.join(workspace, "late"))).to be(false)
      expect(left_behind).to be_empty
    end

    it "keeps the started line out of every command line in the VM" do
      result = confined("cat /proc/[0-9]*/cmdline | tr '\\0' ' '")

      expect(result.started).to be(true)
      expect(result.output).not_to match(/reanimator-confinement\[\h{32}\]/)
    end

    describe "the probe, against confinement broken on purpose" do
      # The real backend, with its `container run` edited.
      def broken(&edit)
        real.tap do |backend|
          original = backend.method(:run_argv)
          allow(backend).to receive(:run_argv) { |**plan| edit.call(original.call(**plan)) }
        end
      end

      # Every refusal is checked for a child of the probe's left unreaped: a
      # forked stand-in that outlived a refusing probe once broke a later
      # spec that expects no children at all.
      def failure_of(backend)
        described_class::Probe.new(backend, net: true).failure
      ensure
        expect { Process.wait(-1, Process::WNOHANG) }.to raise_error(Errno::ECHILD)
      end

      # argv without each named flag and the value after it, or only those
      # whose value starts with `value`.
      def without(argv, *flags, value: "")
        argv.each_with_index.reject do |arg, i|
          (flags.include?(arg) && argv[i + 1].to_s.start_with?(value)) ||
            (i.positive? && flags.include?(argv[i - 1]) && arg.start_with?(value))
        end.map(&:first)
      end

      def without_watchdog
        stub_const("#{described_class}::SUPERVISOR", <<~SH)
          cli=$1 name=$2 parent=$3 started=$4; shift 4
          printf '%s\\n' "$started" | "$@" &
          wait $!
        SH
      end

      it "refuses the host's locale" do
        expect(failure_of(broken { |argv| argv.map { |arg| (arg == "LANG=C.UTF-8") ? "LANG=en_US.UTF-8" : arg } })).to eq("the check was given the host's locale")
      end

      it "refuses a writable root" do
        expect(failure_of(broken { |argv| argv - ["--read-only"] })).to eq("the root filesystem was writable")
      end

      it "refuses capabilities left to the check" do
        expect(failure_of(broken { |argv| without(argv, "--cap-drop") })).to eq("the check could gain capabilities")
      end

      it "refuses a check run as root" do
        expect(failure_of(broken { |argv| without(argv, "--uid", "--gid") })).to eq("the check did not run as uid #{Process.uid}")
      end

      it "refuses a second host path shared" do
        extra = make_repo
        expect(failure_of(broken { |argv| argv.insert(argv.index("--workdir"), "--mount", "type=bind,source=#{File.realpath(extra)},target=/extra") }))
          .to eq("a host path other than the workspace was shared")
      end

      it "refuses a network where egress is denied" do
        expect(failure_of(broken { |argv| without(argv, "--network") - ["--no-dns"] })).to eq("the network held more than loopback")
      end

      it "refuses an unmasked declared secret" do
        expect(failure_of(broken { |argv| without(argv, "--masked-path") })).to eq("a declared secret file was readable")
      end

      it "refuses an unset process limit" do
        expect(failure_of(broken { |argv| without(argv, "--ulimit", value: "nproc=") })).to eq("the process limit was not set")
      end

      it "refuses a teardown that leaves a timed-out check running" do
        without_watchdog # which would tear it down as well
        allow(real).to receive(:teardown).and_return(true)

        expect(failure_of(real)).to eq("a check that timed out kept running")
      end

      it "refuses when nothing tears the VM down after Reanimator is killed outright" do
        without_watchdog

        expect(failure_of(real)).to eq("a check outlived a Reanimator killed outright")
      end

      it "refuses a check whose background process keeps running" do
        stub_const("#{described_class}::WAITER", described_class::WAITER.sub(%(exit "$status"), %(sleep 2; exit "$status")))

        expect(failure_of(real)).to eq("a background process outlived its check")
      end
    end
  end
end
