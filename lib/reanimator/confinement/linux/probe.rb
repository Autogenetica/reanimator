# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "tmpdir"

module Reanimator
  module Confinement
    module Linux
      # Proves, on this host, each property confinement promises before any
      # check is trusted to it - the way ADR-007's probe reads the network
      # namespace rather than trusting `unshare` to have exited zero. It runs
      # the real prefix around a probe command, with the real home directory
      # and toolchain and a throwaway workspace holding declared secrets:
      #
      # - the workspace is writable, and the root filesystem is not
      #   ("Read-only file system", not merely a permission error);
      # - every mount but the workspace and the private scratch is read-only;
      # - an entry of the real $HOME outside the toolchain is not visible
      #   (a home under /tmp would be hidden by the private /tmp alone, so a
      #   fake home could not prove the mask);
      # - the running Ruby is usable, and its directory read-only;
      # - /tmp is private both ways;
      # - a declared secret file and directory are hidden;
      # - a variable outside the allowlist is not passed;
      # - only the check's own processes are visible, under the process limit;
      # - neither the check nor a namespace it makes can lift a mask;
      # - with denied egress, only loopback exists;
      # - a background process does not outlive the check.
      class Probe
        PROVEN = "reanimator-probe: proven"
        SURVIVOR_DELAY = 1 # seconds the background process waits before writing
        TIMEOUT = 30

        def initialize(backend, net:)
          @backend = backend
          @net = net
        end

        # @return [String, nil] the first property that did not hold
        def failure
          Dir.mktmpdir("reanimator-probe") { |dir| run(dir) }
        rescue SystemCallError, IOError => e
          "the probe could not run (#{e.message})"
        end

        private

        attr_reader :backend, :net

        def run(dir)
          layout = build(dir)
          outside = "/tmp/reanimator-probe-outside-#{SecureRandom.hex(6)}"
          inside = "/tmp/reanimator-probe-inside-#{SecureRandom.hex(6)}"
          File.write(outside, "host")
          outcome = BoundedCommand.run(command(layout, outside: outside, inside: inside),
            chdir: layout[:workspace], timeout: TIMEOUT, env: environment, prefix: prefix(layout))
          return reason(outcome) unless outcome.success? && outcome.output.include?(PROVEN)

          Kernel.sleep(SURVIVOR_DELAY + 0.5)
          return "a background process outlived its check" if File.exist?(File.join(layout[:workspace], "late"))
          return "/tmp was shared with the host" if File.exist?(inside)

          nil
        ensure
          FileUtils.rm_f([outside, inside].compact) if outside
        end

        def build(dir)
          workspace = File.join(dir, "workspace")
          FileUtils.mkdir_p(File.join(workspace, "secret-dir"))
          File.write(File.join(workspace, "secret-file"), "token")
          File.write(File.join(workspace, "secret-dir", "credentials"), "token")
          {workspace: workspace, home_entry: home_entry}
        end

        def environment
          @environment ||= CheckEnvironment.for(CheckEnvironment.base.merge("REANIMATOR_PROBE_SECRET" => "token"))
        end

        # Something in the real home that the mask must hide: an entry that
        # neither is nor holds a toolchain directory. Nil when home holds
        # nothing else, and then there is nothing to hide.
        def home_entry
          home = Linux.home_of(environment)
          return unless home

          kept = Linux.toolchain(environment).filter_map { |path| Linux.real(path) }
          Dir.children(home).sort.map { |name| File.join(home, name) }
            .find { |entry| kept.none? { |path| Linux.inside?(path, entry) } }
        end

        def prefix(layout)
          secrets = Secrets.new(paths: %w[secret-file secret-dir].map { |name| File.join(layout[:workspace], name) })
          backend.prefix(workspace: layout[:workspace], env: environment, secrets: secrets,
            limits: ResourceLimits.default, net: net)
        end

        def command(layout, outside:, inside:)
          processes = ResourceLimits.default[:processes]
          home = Linux.home_of(environment)
          writable = [layout[:workspace], "/tmp", "/var/tmp", "/dev/shm", home].compact.map { |path| Linux.q(Linux.real(path) || path) }
          ruby = RbConfig.ruby
          hidden = layout[:home_entry] ? "[ -e #{Linux.q(layout[:home_entry])} ] && no \"the home directory was visible\"" : ":"
          <<~SH
            no() { echo "reanimator-probe: $*"; exit 1; }
            echo written > written || no "the workspace was not writable"
            LC_ALL=C touch /reanimator-probe 2>&1 | grep -q 'Read-only file system' || no "the root filesystem was writable"
            while read -r _ _ _ _ mp opts _; do
              mp=$(printf '%b' "$mp")
              case "$mp" in #{writable.join("|")}|/proc|/proc/*) continue ;; esac
              case "$opts" in ro|ro,*) ;; *) no "$mp stayed writable" ;; esac
            done < /proc/self/mountinfo
            #{hidden}
            [ -x #{Linux.q(ruby)} ] || no "the running Ruby was hidden"
            LC_ALL=C touch #{Linux.q(File.join(File.dirname(ruby), "reanimator-probe"))} 2>&1 | grep -q 'Read-only file system' ||
              no "the Ruby toolchain was writable"
            [ -e #{Linux.q(outside)} ] && no "/tmp was shared with the host"
            echo check > #{Linux.q(inside)} || no "/tmp was not writable"
            grep -q token secret-file 2>/dev/null && no "a declared secret file was readable"
            [ -e secret-dir/credentials ] && no "a declared secret directory was visible"
            [ -n "${REANIMATOR_PROBE_SECRET+set}" ] && no "a variable outside the allowlist was passed"
            [ "$(readlink /proc/1/ns/pid)" = "$(readlink /proc/self/ns/pid)" ] || no "processes outside the check were visible"
            grep -Eq '^Max processes +#{processes} +#{processes} ' /proc/self/limits || no "the process limit was not set"
            umount "$HOME" 2>/dev/null && no "the check could unmount a mask"
            unshare --user --map-root-user --mount sh -c 'umount "$1" || mount -o remount,rw /' probe "$HOME" 2>/dev/null &&
              no "a namespace made by the check could lift a mask"
            #{net ? "#{EgressControl::LOOPBACK_ONLY} || no \"the network namespace held more than loopback\"" : ":"}
            (sleep #{SURVIVOR_DELAY}; touch late) >/dev/null 2>&1 &
            echo "#{PROVEN}"
          SH
        end

        def reason(outcome)
          said = outcome.output[/(?:reanimator-probe:|#{Linux::MARK}) (.+)$/o, 1] || outcome.output.lines.first&.strip
          return "the probe timed out" if outcome.timed_out?
          return "the probe failed with no output" if said.nil? || said.empty?

          said
        end
      end
    end
  end
end
