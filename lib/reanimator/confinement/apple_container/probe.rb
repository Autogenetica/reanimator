# frozen_string_literal: true

require "fileutils"
require "pty"
require "securerandom"
require "shellwords"
require "tmpdir"

module Reanimator
  module Confinement
    class AppleContainer
      # Proves, on this Mac, each property the backend claims before any
      # check is trusted to it, with exactly the launch a check gets, around
      # a throwaway workspace holding declared secrets, beside a file that
      # must stay out of sight, with a terminal and a descriptor held open on
      # the host:
      #
      # - the check runs on Linux, as the invoking user's uid, holding no
      #   capabilities and unable to gain any over the VM (an empty bounding
      #   set; a user namespace it makes holds some of its own);
      # - the workspace is writable, and what it writes is on the host; the
      #   root filesystem is not ("Read-only file system");
      # - /tmp, /var/tmp and home are the VM's own and writable;
      # - the workspace is the only host path shared, it stands at the
      #   checkout's path in place of the original, and neither the host's
      #   home nor a file beside the workspace is there;
      # - the declared secret file and directory are hidden;
      # - no variable outside the allowlist, and no host path, is passed;
      # - no terminal can be opened and none is visible; the VM's first
      #   process and the check hold no descriptor beyond 0-2, and the
      #   check's input is /dev/null;
      # - no disk device can be read, and no device but the basic ones
      #   written;
      # - the CPU, open-file and process limits are set, and the process
      #   limit holds: twice as many processes as it allows are started and
      #   counted;
      # - the VM's memory is the limit;
      # - with denied egress, only loopback exists (the image's own
      #   resolv.conf may still name a server, which nothing can reach);
      # - the started line is in no command line in the VM;
      # - a background process does not outlive its check;
      # - a check that times out is stopped, its container gone, and what
      #   it would have done later never happens;
      # - a check whose Reanimator is killed outright (SIGKILL, so no Ruby
      #   code of its runs) is torn down by the host watchdog: a forked
      #   stand-in for Reanimator starts one and kills itself.
      class Probe
        PROVEN = "reanimator-probe: proven"
        SURVIVOR_DELAY = 1
        PROCESSES = 16
        TIMEOUT = 60
        TIMED_OUT_AFTER = 2
        BOOT = 2 # seconds a VM may take to start, and then some
        ORPHANED_AT = 1.5 # seconds before the stand-in for Reanimator kills itself
        ORPHAN_AFTER = 4 # seconds before its check would write
        BASIC_DEVICES = %w[null zero full random urandom tty ptmx].freeze

        def initialize(backend, net:)
          @backend = backend
          @net = net
        end

        # @return [String, nil] the first property that did not hold
        def failure
          Dir.mktmpdir("reanimator-probe", Linux.temporary_directory) { |dir| run(File.realpath(dir)) }
        rescue SystemCallError, IOError => e
          "the probe could not run (#{e.message})"
        end

        private

        attr_reader :backend, :net

        def run(dir)
          workspace = File.join(dir, "workspace")
          FileUtils.mkdir_p(File.join(workspace, "secret-dir"))
          File.write(File.join(workspace, "secret-file"), "token")
          File.write(File.join(workspace, "secret-dir", "credentials"), "token")
          checkout = File.join(dir, "checkout")
          FileUtils.mkdir_p(checkout)
          [File.join(dir, "beside"), File.join(checkout, "original")].each { |path| File.write(path, "host") }

          outcome, ended = with_a_terminal_open { launch(workspace, command(workspace, checkout, File.join(dir, "beside")), origin: checkout) }
          return reason(outcome) unless outcome.success? && outcome.output.include?(PROVEN)
          return "the check's container could not be removed" unless ended
          return "what the check wrote did not reach the host" unless File.exist?(File.join(workspace, "written"))

          # The stand-in is always waited for and its container torn down,
          # whatever else fails, so no child of Reanimator's is left behind.
          orphan = orphaned(dir)
          failure = crowded || timed_out || survivor(workspace)
          [failure, outlived(orphan)].compact.first
        end

        def survivor(workspace)
          Kernel.sleep(SURVIVOR_DELAY + 0.5)
          "a background process outlived its check" if File.exist?(File.join(workspace, "late"))
        end

        # Runs the probe command exactly as a check runs. Returns the outcome
        # and whether the container was gone after.
        def launch(workspace, command, origin: workspace, timeout: TIMEOUT, limits: self.limits)
          nonce = SecureRandom.hex(16)
          plan = backend.launch(workspace: workspace, origin: origin, env: environment, secrets: secrets(workspace), limits: limits,
            net: net, nonce: nonce, name: "reanimator-probe-#{SecureRandom.hex(6)}")
          outcome = begin
            BoundedCommand.run(command, chdir: workspace, timeout: timeout, env: plan.env, prefix: plan.prefix,
              rlimits: plan.rlimits)
          ensure
            ended = plan.teardown.call
          end
          line = "#{Confinement.started_line(nonce)}\n"
          outcome.started = outcome.output.start_with?(line)
          [outcome, ended]
        end

        def with_a_terminal_open
          PTY.open do |_primary, _replica|
            File.open(File::NULL, "w") do |held|
              held.close_on_exec = false
              yield
            end
          end
        end

        def environment
          @environment ||= CheckEnvironment.for(CheckEnvironment.base.merge("REANIMATOR_PROBE_SECRET" => "token"))
        end

        def secrets(workspace)
          Secrets.new(paths: %w[secret-file secret-dir].map { |name| File.join(workspace, name) })
        end

        def limits = ResourceLimits.new(processes: PROCESSES)

        def q(text) = Shellwords.escape(text)

        def command(workspace, checkout, beside)
          home = CheckEnvironment.base["HOME"].to_s
          values = limits
          <<~SH
            no() { echo "reanimator-probe: $*"; exit 1; }
            [ "$(uname -s)" = Linux ] || no "the check did not run on Linux"
            [ "$(id -u)" = #{Process.uid} ] || no "the check did not run as uid #{Process.uid}"
            grep -Eq '^CapEff:[[:space:]]+0+$' /proc/self/status || no "the check held capabilities"
            grep -Eq '^CapBnd:[[:space:]]+0+$' /proc/self/status || no "the check could gain capabilities"
            echo written > written || no "the workspace was not writable"
            LC_ALL=C touch /reanimator-probe 2>&1 | grep -q 'Read-only file system' || no "the root filesystem was writable"
            for d in /tmp /var/tmp #{AppleContainer::GUEST_HOME}; do touch "$d/probe" 2>/dev/null || no "$d was not writable"; done
            [ "$LANG" = #{AppleContainer::LOCALE} ] && [ -z "$LC_ALL$LANGUAGE" ] || no "the check was given the host's locale"
            [ "$HOME" = #{AppleContainer::GUEST_HOME} ] || no "home was not the VM's own"
            shared=$(awk '$3 ~ /^(virtiofs|9p|fuse)/ { print $2 }' /proc/mounts)
            [ "$shared" = #{q checkout} ] || no "a host path other than the workspace was shared"
            [ "$PWD" = #{q checkout} ] || no "the check did not run at the checkout's path"
            [ -e #{q checkout}/original ] && no "the checkout the workspace was copied from was visible"
            [ -e #{q workspace} ] && no "the workspace was visible at its own path"
            #{home.empty? ? ":" : "[ -e #{q home} ] && no \"the home directory #{home} was visible\""}
            [ -e #{q beside} ] && no "a file beside the workspace was visible"
            grep -q token secret-file 2>/dev/null && no "a declared secret file was readable"
            [ -e secret-dir/credentials ] && no "a declared secret directory was visible"
            [ -n "${REANIMATOR_PROBE_SECRET+set}" ] && no "a variable outside the allowlist was passed"
            #{home.empty? ? ":" : "env | grep -qF #{q home} && no \"a host path reached the check's environment\""}
            (: < /dev/tty) 2>/dev/null && no "the check could open a terminal"
            { [ -t 0 ] || [ -t 1 ] || [ -t 2 ]; } && no "the check had a terminal"
            [ -z "$(ls -A /dev/pts 2>/dev/null | grep -v '^ptmx$')" ] || no "a terminal was visible"
            [ "$(ls /proc/1/fd | tr '\\n' ' ')" = "0 1 2 " ] || no "the VM's first process held a descriptor beyond 0-2"
            [ "$(sh -c 'ls /proc/$$/fd; :' | tr '\\n' ' ')" = "0 1 2 " ] || no "the check held a descriptor beyond 0-2"
            [ "$(readlink /proc/$$/fd/0)" = /dev/null ] || no "the check's input was not /dev/null"
            for d in /dev/*; do
              [ -L "$d" ] && continue
              [ -b "$d" ] && { [ -r "$d" ] || [ -w "$d" ]; } && no "the disk device $d was open to the check"
              [ -c "$d" ] && [ -w "$d" ] && case " #{BASIC_DEVICES.join(" ")} " in *" ${d#/dev/} "*) ;; *) no "the device $d was writable" ;; esac
            done
            grep -Eq '^Max cpu time +#{values[:cpu_seconds]} +#{values[:cpu_seconds] + ResourceLimits::CPU_GRACE} ' /proc/self/limits || no "the CPU limit was not set"
            grep -Eq '^Max open files +#{values[:open_files]} +#{values[:open_files]} ' /proc/self/limits || no "the open-file limit was not set"
            grep -Eq '^Max processes +#{PROCESSES} +#{PROCESSES} ' /proc/self/limits || no "the process limit was not set"
            [ "$(cat /sys/fs/cgroup/memory.max)" = #{values[:memory_mb] * 1024 * 1024} ] || no "the VM's memory was not limited"
            #{net ? network_checks : ":"}
            cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\\0' ' ' | grep -Eq '\\[[0-9a-f]{32}\\]: started' && no "the started line was in a command line"
            (sleep #{SURVIVOR_DELAY}; touch late) >/dev/null 2>&1 &
            echo "#{PROVEN}"
          SH
        end

        def network_checks
          <<~SH.strip
            [ "$(ls /sys/class/net | tr '\\n' ' ')" = "lo " ] || no "the network held more than loopback"
          SH
        end

        # Starts twice as many processes as the probe's limit allows and
        # counts what ran, as the Linux probe does.
        def crowded
          Dir.mktmpdir("reanimator-probe", Linux.temporary_directory) do |dir|
            outcome, = launch(File.realpath(dir),
              "(for i in $(seq #{PROCESSES * 2}); do sleep 2 & done; set -- /proc/[0-9]*; echo $# > processes) " \
                ">/dev/null 2>&1; n=0; [ ! -f processes ] || read -r n < processes; echo \"processes=$n\"")
            count = outcome.output[/processes=(\d+)/, 1]
            if count.nil?
              reason(outcome)
            elsif count.to_i > PROCESSES
              "the process limit did not hold (#{count} processes ran under a limit of #{PROCESSES})"
            end
          end
        end

        # A check that outlives its time is stopped, its container is gone,
        # and what it meant to do later never happens.
        def timed_out
          Dir.mktmpdir("reanimator-probe", Linux.temporary_directory) do |dir|
            workspace = File.realpath(dir)
            started = BoundedCommand.clock
            outcome, ended = launch(workspace, "echo up; sleep #{TIMED_OUT_AFTER + 1}; touch late", timeout: TIMED_OUT_AFTER)
            next reason(outcome) unless outcome.timed_out?
            next "a check that timed out kept its container" unless ended

            # Past when it would have written, VM boot included.
            sleep_until(started + TIMED_OUT_AFTER + 1 + BOOT)
            "a check that timed out kept running" if File.exist?(File.join(workspace, "late"))
          end
        end

        # A stand-in for Reanimator, forked, starts a check and SIGKILLs
        # itself while the check runs. Checked by {#outlived} once the rest
        # of the probe has given the watchdog time.
        def orphaned(dir)
          workspace = File.join(dir, "orphan")
          Dir.mkdir(workspace)
          name = "reanimator-probe-#{SecureRandom.hex(6)}"
          pid = Process.fork do
            plan = backend.launch(workspace: workspace, env: environment, secrets: Secrets.none, limits: limits, net: net,
              nonce: SecureRandom.hex(16), name: name)
            Thread.new do
              BoundedCommand.run("sleep #{ORPHAN_AFTER}; touch late", chdir: workspace, timeout: TIMEOUT, env: plan.env,
                prefix: plan.prefix)
            end
            Kernel.sleep(ORPHANED_AT)
            Process.kill(:KILL, Process.pid)
          end
          {pid: pid, workspace: workspace, name: name, started: BoundedCommand.clock}
        end

        def outlived(orphan)
          Process.wait(orphan[:pid])
          sleep_until(orphan[:started] + ORPHAN_AFTER + BOOT)
          gone = backend.gone?(orphan[:name])
          return "a check outlived a Reanimator killed outright" if File.exist?(File.join(orphan[:workspace], "late"))

          "a check's container outlived a Reanimator killed outright" unless gone
        ensure
          backend.teardown(orphan[:name]) if orphan
        end

        # Waits until a moment on BoundedCommand's monotonic clock.
        def sleep_until(moment) = Kernel.sleep([moment - BoundedCommand.clock, 0].max)

        def reason(outcome)
          return "the probe timed out" if outcome.timed_out?

          said = outcome.output.scan(/(?:reanimator-probe:|reanimator-confinement(?:\[\h+\])?:) (.+)$/).flatten
            .reject { |line| line == "started" }.first || outcome.output.lines.reject { |line| line.include?("reanimator-confinement[") }.first&.strip
          return "the probe failed with no output" if said.nil? || said.empty?

          said
        end
      end
    end
  end
end
