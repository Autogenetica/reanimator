# frozen_string_literal: true

require "json"
require "securerandom"
require "shellwords"
require "tmpdir"

module Reanimator
  module Confinement
    # Confines a check on an Apple-silicon Mac with Apple's `container`
    # (ADR-010 decision 2): each check runs in a Linux virtual machine of its
    # own, from the official `ruby` image pinned below, and the VM is gone
    # when the check ends.
    #
    # Reanimator never installs `container`, starts its services or pulls an
    # image. It probes for a recent enough `container`, running services and
    # the pinned image, then proves each property with a probe run ({Probe}),
    # and refuses otherwise.
    #
    # What the VM is given (`container run`):
    #
    # - the disposable copy, the one host path shared, read-write; nothing
    #   else of the host - no home, no credential files, no sockets;
    # - a read-only root, and private tmpfs for /tmp, /var/tmp and a home;
    # - each declared secret inside the copy masked;
    # - the invoking user's uid and gid, no capabilities at all, no terminal;
    # - only an allowlist of environment variables, never a host path;
    # - with denied egress, no network but loopback (`--network none`);
    # - CPU and memory for the whole VM, and per-process rlimits.
    #
    # The check runs on Linux arm64, not on macOS, and the report says so.
    class AppleContainer
      # 1.8.0 is the release this backend was built and proven against; it
      # also carries the fix for GHSA-xwgf-4rc5-p4m4 (an image's bare-name
      # environment entries filled from the launching process, before 1.2.0).
      MINIMUM_VERSION = Gem::Version.new("1.8.0")
      MINIMUM_MACOS = 26

      # The official images, by the digest of their multi-platform index,
      # read from Docker Hub's registry on 2026-12-18. Bump deliberately: a
      # repository never chooses the image its checks are graded in (ADR-010
      # decision 6). The person running Reanimator pulls the one its
      # contract's Ruby floor needs.
      REPOSITORY = "docker.io/library/ruby"
      IMAGES = {
        "3.2" => "sha256:d3bcbd845d26ae1efafcc987f641aa9ac796267b9b857e0f196a2b05070c8330",
        "3.3" => "sha256:b4412f52b305201f13b9e4b7c6b3596b9cdc8c86de7c5ded37baa4af80ac2da9",
        "3.4" => "sha256:c06fcd0ae2ea3125d5dd9f4456f6d09afecaa44fccef3c57ee1ac6912165232e",
        "4.0" => "sha256:d5115d88dd8b35eaea515d02f12c29aba5d2c4db287016914201b2f008a76476"
      }.freeze

      CPUS = 4
      GUEST_HOME = "/home/reanimator"
      # Private scratch space, and what part of the VM's memory each may take.
      # Together less than the whole: files in them are in that memory, and
      # one that could fill it stalled the VM, or ended it, before anything
      # could say why.
      SHARES = {"/tmp" => 2, "/var/tmp" => 8, GUEST_HOME => 8}.freeze
      SCRATCH = SHARES.keys.freeze
      # What the VM runs on, where no checkout can stand.
      SYSTEM = %w[/bin /sbin /lib /usr/bin /usr/lib /usr/local/bin /usr/local/lib /etc /proc /sys /dev /run /tmp /var/tmp].freeze

      # What `container` itself is started with: nothing of Reanimator's
      # environment, so no variable of the user's can reach the VM through
      # it, whatever the CLI does with its own environment.
      CLI_ENV = {"PATH" => "/usr/bin:/bin:/usr/sbin:/sbin"}.freeze

      # The check's environment is the allowlist ({CheckEnvironment}) less
      # every name that holds a host path: PATH, the GEM_* and RUBY_* paths,
      # BUNDLE_PATH and the like would point a Linux check at macOS
      # directories. The image sets its own PATH and gem directories. The
      # locale is not passed either: the image has none of a Mac's
      # (en_US.UTF-8), and Ruby then reads files as US-ASCII.
      PASSED = %w[
        USER LOGNAME TERM TZ CI NO_COLOR RUBY_YJIT_ENABLE
        BUNDLE_WITHOUT BUNDLE_WITH BUNDLE_FROZEN BUNDLE_DEPLOYMENT BUNDLE_JOBS BUNDLE_RETRY
      ].freeze

      LOCALE = "C.UTF-8"

      # A check that runs through the repository's bundle needs its gems
      # installed, which this backend cannot do yet (ADR-010 decision 7). It
      # is not run confined: it would fail for want of gems, which proves
      # nothing about the code.
      BUNDLED = %r{(?:\A|[\s;&|(`])(?:bundle|bundler|rake|rspec|rubocop|standardrb)(?=\s|\z|[;&|)`])}

      # How a check that started reads when it lacked its gems after all.
      GEMS_MISSING = /Bundler::GemNotFound|Could not find (?:gem|.+ in locally installed gems)|bundler: command not found|Run `bundle install`|cannot load such file|Could not reach host|Bundler::(?:HTTPError|PermissionError|ReadOnlyFileSystemError)|Read-only file system.*\/bundle|RubyVersionMismatch|Your Ruby version is|Exec format error|^make(?:\[\d+\])?: (?:\S+: No such file or directory|\*\*\* .* Error 12[67]$)/

      # How a program reads that asked for the name of the uid it runs as: the
      # image has none for the user's, and `container` can share no single
      # file, so no passwd entry can be given to it.
      NAMELESS = /cannot find name for user ID #{Process.uid}\b|unknown uid #{Process.uid}\b|uid not found: #{Process.uid}\b|can't find user for (?:#{Process.uid}|#{Regexp.escape(ENV["USER"].to_s)})\b|user #{Regexp.escape(ENV["USER"].to_s)} doesn't exist/

      # Seconds between the host watchdog's looks at whether Reanimator is
      # still there.
      WATCH = 1
      ASKED = 10 # seconds it waits for each answer of the service

      # What runs on the host around `container run`. The started line
      # reaches the VM on the CLI's input. A watchdog in the background
      # tears the container down if Reanimator itself goes away (killed
      # outright, so no Ruby code of its runs): the CLI ending does not
      # stop a container, and macOS has no parent-death signal.
      #
      # It is in a process group of its own (`set -m`), so that ending a
      # check's group, as a timeout does, leaves it to watch until the
      # container is gone. It knows Reanimator by its pid and when that
      # started, and takes a zombie for gone.
      SUPERVISOR = <<~SH
        cli=$1 name=$2 parent=$3 started=$4; shift 4
        printf '%s\\n' "$started" | "$@" &
        run=$!
        exec 2>/dev/null # what the shell itself says is not the check's
        born=$(TZ=UTC ps -o lstart= -p "$parent")
        set -m
        (
          alive() {
            case "$(ps -o stat= -p "$parent")" in ''|Z*) return 1 ;; esac
            [ "$(TZ=UTC ps -o lstart= -p "$parent")" = "$born" ]
          }
          # Gone only where the service says so: one that does not answer
          # has not said that the container is.
          # The service may never answer, and what is asked next matters more.
          ask() {
            "$cli" "$@" & asked=$!
            i=0
            while kill -0 "$asked" && [ "$i" -lt #{ASKED * 10} ]; do sleep 0.1; i=$((i + 1)); done 2>/dev/null
            kill -KILL "$asked" 2>/dev/null; wait "$asked" 2>/dev/null
          }
          gone() { case "$(ask inspect "$name" 2>&1)" in *"not found: $name"*) return 0 ;; *) return 1 ;; esac; }
          while :; do
            # Once the CLI has ended nobody needs its container, and one still
            # being made may appear after it was asked for.
            if ! alive || ! kill -0 "$run"; then
              kill -KILL "$run"
              for i in 1 2 3 4 5 6 7 8 9 10; do
                ask kill "$name"; ask delete --force "$name"
                sleep #{WATCH} # one still being made may appear only now
                gone && exit 0
              done
              exit 1
            fi
            sleep #{WATCH}
          done
        ) </dev/null >/dev/null 2>&1 &
        set +m
        wait "$run"
      SH

      # Said by the VM of a check that ended by a signal, or as if by one. An
      # exit status like that without it is of a VM that was lost, not of
      # the check.
      ENDED = "reanimator-confinement: the check ended with status"

      # What runs first in the VM, as its PID 1: it prints the started line
      # it was handed, runs the check as a child - never PID 1 itself, which
      # would drop signals with default disposition, SIGXCPU among them -
      # with no input, and says so when the VM's memory ran out.
      WAITER = <<~SH
        IFS= read -r started || { echo 'reanimator-confinement: the check was never handed its start' >&2; exit 125; }
        exec </dev/null
        limit=$1; shift
        printf '%s\\n' "$started"; unset started
        "$@"
        status=$?
        peak=0; read -r peak 2>/dev/null </sys/fs/cgroup/pids.peak
        if [ "$status" -ne 0 ] && [ "$peak" -ge "$limit" ]; then
          echo 'reanimator-confinement: the check met its process limit (fork: Resource temporarily unavailable)' >&2
        fi
        [ "$status" -eq 0 ] || df -P #{SCRATCH.join(" ")} 2>/dev/null | while read -r _ _ _ free _; do
          [ "$free" != 0 ] || echo 'reanimator-confinement: the check filled its scratch space (No space left on device)' >&2
        done
        [ "$status" -lt 128 ] || echo "#{ENDED} $status" >&2
        if [ "$status" -ne 0 ] && grep -q '^oom_kill [1-9]' /sys/fs/cgroup/memory.events 2>/dev/null; then
          echo 'reanimator-confinement: the check ran out of memory' >&2
        fi
        exit "$status"
      SH

      attr_reader :ruby, :image, :net

      # @param ruby [String, nil] the contract's Ruby floor, major.minor
      # @param image [String, nil] an image reference, for specs only; by
      #   default the pinned image for the floor
      def self.for(ruby) = new(ruby)

      def initialize(ruby, image: nil, cli: nil)
        @ruby = ruby
        @image = image || (IMAGES[ruby] && "#{REPOSITORY}@#{IMAGES[ruby]}")
        @cli = cli
        @net = false
      end

      # No link that leads out of the checkout: nothing but the copy is shared.
      def reaches?(_path, _origin, secrets: nil) = false

      def here? = RUBY_PLATFORM.include?("darwin")

      def description
        "confined to its workspace in Apple container, proven on this host: each check ran on Linux arm64 in a " \
          "virtual machine of its own (#{image_name}), not on macOS; only its copy shared, read-only system, private " \
          "/tmp, nothing of your home, of Reanimator's environment only allowlisted settings, no capabilities, no terminal, no process outlives " \
          "its check, and its VM is torn down within about #{WATCH + 1}s of Reanimator being killed outright" \
          "#{"; its VM has the container network: the internet, other containers, and services on this Mac reachable from it" unless net}"
      end

      # How egress is denied when this backend denies it.
      def network_denial = "network egress denied: each check's VM has no network but loopback (--network none)"

      # The limits as they hold here: memory and processes bound the whole
      # check, CPU time and open files each process.
      def describe_limits(limits)
        "limits per check (its VM) #{CPUS} CPUs, #{limits[:memory_mb]} MiB of memory for its processes and its " \
          "/tmp (half of it at most), /var/tmp and home (an eighth each) together, #{limits[:processes]} processes; per process #{limits[:cpu_seconds]}s " \
          "CPU, #{limits[:open_files]} open files; not limited: disk in the workspace, and in the log " \
          "`container` keeps of its output while it runs"
      end

      # Limits that bound the whole check here, as {ResourceLimits#explain}
      # words them.
      def limit_scope = {memory_mb: ["memory", "check"], processes: ["process count", "check"]}

      def image_name = "ruby:#{ruby}, #{image}"

      # Why a check cannot be run confined here, or nil. Decided before it
      # runs: under a posture that requires confinement it is not run, and
      # otherwise it runs unconfined and the report says so.
      def unsupported(command, workspace:, secrets:, origin: workspace, host: CheckEnvironment.base)
        if bundled?(command, origin)
          return "it runs through the repository's bundle, and confinement on macOS cannot install gems yet " \
            "(ADR-010 decision 7), so it would fail for want of them, which proves nothing about the code"
        end

        covering = declared(secrets, host).find { |path| inside?(real(workspace), path) }
        return "the declared secret #{covering} holds the check's workspace, so it cannot be hidden without hiding the check" if covering

        place = real(origin) || origin
        return "the checkout #{place} stands where the virtual machine's own system does" if SYSTEM.any? { |dir| inside?(dir, place) || (!SCRATCH.include?(dir) && inside?(place, dir)) }

        odd = [real(workspace), place].find { |path| path.match?(/[,=]/) }
        "its path #{odd} holds a comma or an equals sign, which `container --mount` cannot take" if odd
      end

      # Why a confined check that failed proves nothing - it lacked gems -
      # or nil. Only a failed check is read this way, so a misreading turns
      # a failure into an error - both block - and never anything into a pass.
      def unmet(outcome)
        if outcome.output.match?(NAMELESS)
          return "The check asked for the name of the user it runs as, and your uid (#{Process.uid}) has none in the virtual machine, so " \
            "whether the code works is unknown."
        end

        # 127 is the shell's word for a program that is not there.
        return unless outcome.exit_code == 127 || outcome.output.match?(GEMS_MISSING)

        "The check could not find the code or the program it needs: confinement on macOS runs the image's Ruby with no gems " \
          "installed (ADR-010 decision 7), so whether the code works is unknown."
      end

      # Why a check that started says nothing of the code: its VM, or the
      # `container` that ran it, was ended from outside; or nil. Output that
      # was cut may have lost what the VM said, and then it cannot be told.
      # Nor does one that filled its scratch space, which is a limit of the VM's.
      def lost(outcome)
        if outcome.output.match?(/No space left on device|ENOSPC/)
          return "The check seems to have run out of space, which in its virtual machine is a part of security.limits.memory_mb, so whether the code works is unknown."
        end
        return unless outcome.signal || outcome.exit_code.to_i >= 128
        return if outcome.output.include?(ENDED)
        return "The check printed too much to tell whether it or its virtual machine was ended." if outcome.output.end_with?(BoundedCommand::TRUNCATED)

        "The check's virtual machine was lost while it ran, so nothing is known about the code."
      end

      # A check ran on another system than the one Reanimator runs on, so its
      # failure may be of the difference: another Ruby, no gems, no program
      # but the image's. What it lacks cannot be listed whole ({#unmet} knows
      # the usual), so every failure says where it was.
      def elsewhere = "in a Linux virtual machine with the ruby:#{ruby} image and no gems, which may be why"

      # @param workspace [String] the disposable copy, the one shared path
      # @param origin [String] the checkout it was copied from, at whose path
      #   the check finds it, as on Linux (ADR-010 item 25)
      # @param env [Hash] the check's environment ({CheckEnvironment})
      # @param host [Hash] Reanimator's own environment, from which home is
      #   read to expand `~/` in declared secrets
      # @param secrets [Secrets]
      # @param limits [ResourceLimits]
      # @param net [Boolean] deny network egress
      # @param nonce [String] see {Confinement.started_line}
      # @param name [String] the container's name, never derived from the nonce
      # The limits bind the check inside the VM (`--ulimit`, `--memory`), not
      # `container` itself on the host, which they could only stop from
      # starting the VM.
      # @return [ExecutionBoundary::Launch]
      def launch(workspace:, env:, secrets:, limits:, net:, nonce:, origin: workspace, host: CheckEnvironment.base,
        name: "reanimator-#{SecureRandom.hex(8)}")
        argv = run_argv(workspace: workspace, origin: origin, env: env, secrets: secrets, limits: limits, net: net, host: host, name: name)
        ExecutionBoundary::Launch.new(
          prefix: ["/bin/sh", "-c", SUPERVISOR, "reanimator-container", cli, name, Process.pid.to_s,
            Confinement.started_line(nonce), *argv],
          env: CLI_ENV,
          teardown: -> { teardown(name) },
          rlimits: {}
        )
      end

      # `container run`, up to the image and the waiter that runs the check.
      def run_argv(workspace:, origin:, env:, secrets:, limits:, net:, host:, name:)
        place = real(origin) || origin
        [
          cli, "run", "--rm", "--name", name, "--progress", "none", "--interactive",
          "--read-only", "--cap-drop", "ALL", "--uid", Process.uid.to_s, "--gid", Process.gid.to_s,
          "--cpus", CPUS.to_s, "--memory", "#{limits[:memory_mb]}M",
          "--ulimit", "cpu=#{limits[:cpu_seconds]}:#{limits[:cpu_seconds] + ResourceLimits::CPU_GRACE}",
          "--ulimit", "nofile=#{limits[:open_files]}:#{limits[:open_files]}",
          "--ulimit", "nproc=#{limits[:processes]}:#{limits[:processes]}",
          *(net ? %w[--network none --no-dns] : []),
          # The copy last, since the checkout it stands for may be in /tmp.
          *SHARES.flat_map { |dir, part| ["--mount", "type=tmpfs,target=#{dir},size=#{limits[:memory_mb] / part}m"] },
          "--mount", "type=bind,source=#{real(workspace)},target=#{place}",
          *masked(workspace, place, secrets, host).flat_map { |path| ["--masked-path", path] },
          "--workdir", place,
          *guest_env(env).flat_map { |key, value| ["--env", "#{key}=#{value}"] },
          "--entrypoint", "/bin/sh", image, "-c", WAITER, "reanimator-check", limits[:processes].to_s
        ]
      end

      # The check's environment as the VM gets it: only names that hold no
      # host path, less what the contract drops (already gone from env), and
      # a home of the VM's own unless the contract dropped HOME.
      def guest_env(env)
        passed = env.slice(*PASSED).merge("LANG" => LOCALE)
        env.key?("HOME") ? passed.merge("HOME" => GUEST_HOME) : passed
      end

      # Declared secrets inside the copy, which is shared, as the VM sees
      # them. Everything else of the host is never shared at all.
      def masked(workspace, place, secrets, host)
        top = real(workspace)
        declared(secrets, host).select { |path| path != top && inside?(path, top) }
          .map { |path| File.join(place, path.delete_prefix(top)) }
      end

      def declared(secrets, host)
        secrets.expanded_paths(host["HOME"]).filter_map { |path| real(path) }
      end

      # Kills and deletes the container, then confirms it is gone.
      # @return [Boolean] whether no container of that name remains
      def teardown(name)
        Thread.handle_interrupt(SignalException => :never) do
          query(cli, "kill", name)
          query(cli, "delete", "--force", name)
          gone?(name)
        end
      end

      # Whether the service says that there is no such container. One that
      # does not answer, or not in time, has said nothing.
      def gone?(name)
        answer = query(cli, "inspect", name)
        !answer.success? && !answer.timed_out? && answer.output.include?("not found: #{name}")
      end

      # Why confinement is not proven on this host, or nil. See {Probe}.
      def unproven(net:)
        @net = net
        return "Apple container runs only on macOS, not #{RUBY_PLATFORM}" unless here?

        precondition || Probe.new(self, net: net).failure
      end

      # The first thing missing before a probe run is worth making.
      def precondition
        return "Apple container needs Apple silicon" unless query("/usr/sbin/sysctl", "-n", "hw.optional.arm64").output.strip == "1"

        macos = query("/usr/bin/sw_vers", "-productVersion").output.strip
        return "Apple container needs macOS #{MINIMUM_MACOS} or later (this is macOS #{macos})" if macos.to_i < MINIMUM_MACOS
        return "Apple's `container` is not installed (not found in a root-owned system directory: #{SystemTools::DIRS.join(", ")}; PATH is not searched)" unless cli

        version = query(cli, "--version").output[/version (\d+(?:\.\d+)+)/, 1]
        return "could not read the version of #{cli}" unless version
        return "container #{version} is older than #{MINIMUM_VERSION}, the oldest this was proven with" if Gem::Version.new(version) < MINIMUM_VERSION
        return "container's services are not running (start them with `container system start`)" unless running?

        image_missing
      end

      def running?
        status = query(cli, "system", "status")
        status.success? && status.output.match?(/^status\s+running$/)
      end

      # Why the pinned image cannot be used, or nil.
      def image_missing
        return "no Ruby floor could be read from the repository (required_ruby_version in a gemspec, or ruby in a Gemfile, written plainly), so no toolchain image can be chosen" unless ruby
        return "no image is pinned for Ruby #{ruby} (pinned: #{IMAGES.keys.join(", ")})" unless image

        found = query(cli, "image", "inspect", image)
        return if found.success? && present?(found.output)

        "the pinned image for Ruby #{ruby} is not present; pull it with `container image pull #{image}`"
      end

      # Whether `image inspect` describes the pinned digest with a variant
      # for this machine.
      def present?(json)
        described = JSON.parse(json)
        digest = image.split("@", 2)[1]
        Array(described).any? do |entry|
          (digest.nil? || entry.dig("configuration", "descriptor", "digest") == digest) &&
            Array(entry["variants"]).any? { |variant| variant.dig("platform", "architecture") == "arm64" }
        end
      rescue JSON::ParserError
        false
      end

      # The `container` CLI, never through PATH, where a relative entry leads
      # into the repository: one of its own could answer for the proof.
      def cli = @cli ||= SystemTools.path("container")

      # Runs a host command with nothing of Reanimator's environment.
      def query(*argv)
        BoundedCommand.run(Shellwords.join(argv), chdir: "/", timeout: 30, env: CLI_ENV)
      end

      # Asked of the checkout, never of the copy: a check could put a link
      # there, and learn from the answer whether what it leads to exists.
      def bundled?(command, checkout)
        top = real(checkout) or return false
        command.match?(BUNDLED) && %w[Gemfile gems.rb].filter_map { |file| real(File.join(top, file)) }.any? { |path| inside?(path, top) }
      end

      # Paths are compared as the Linux backend compares them.
      def real(path) = Linux.real(path)

      def inside?(path, dir) = Linux.inside?(path, dir)
    end
  end
end
