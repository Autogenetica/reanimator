# frozen_string_literal: true

require "rbconfig"
require "securerandom"
require "shellwords"
require "tmpdir"

module Reanimator
  module Confinement
    # Confines a check with unprivileged Linux namespaces (ADR-010), the same
    # `unshare` that {EgressControl} uses for the network.
    #
    # An outer user namespace, in which the setup is root, builds the check's
    # view of the filesystem in its own mount namespace:
    #
    # - every mount re-mounted read-only;
    # - the disposable workspace bind-mounted back read-write;
    # - /tmp, /var/tmp, /dev/shm and $HOME replaced by directories of one
    #   private scratch tmpfs, sized by the memory limit and shared, so the
    #   four together hold no more than that;
    # - the Ruby, gem and Bundler directories under $HOME bound back
    #   read-only so `bundle exec` works, with known credential files in
    #   them masked again;
    # - the user's runtime directory and the common system sockets (Docker,
    #   containerd, D-Bus, ...) masked, since a socket on a read-only mount
    #   still accepts connections;
    # - each path the contract declares secret masked, and a check refused
    #   outright when a declared secret holds its own workspace;
    # - a terminal namespace (devpts) of its own, so no other terminal of
    #   the user's is there to write to;
    # - a fresh /proc for a new PID namespace, so the check sees only its own
    #   processes (another process's /proc/<pid>/environ is out of reach) and,
    #   when it ends, every process it started ends with it;
    # - a new IPC namespace, and with denied egress a new network namespace.
    #
    # The command itself then runs in a second, inner user namespace mapped to
    # the invoking user's own uid. Entering it locks every mount above - the
    # kernel will not let a less privileged namespace unmount a mask or make a
    # read-only mount writable - and the command, not root there, holds no
    # capabilities at all. Without that second step a check would be root in
    # the namespace that made the masks, and could simply unmount them.
    module Linux
      UNSHARE = %w[unshare --user --map-root-user --mount --pid --ipc --fork --kill-child].freeze

      # Where staged mounts wait while the masks go up. It is covered by a
      # private tmpfs of its own before the check runs.
      STAGE = "/dev/shm"

      # The one tmpfs that backs every private, writable directory.
      SCRATCH = "#{STAGE}/scratch"

      # Credential files a check never needs, under a home whose toolchain
      # directories are bound back: Rubygems' API keys, Bundler's user
      # config (where `bundle config` keeps source credentials) and netrc.
      CREDENTIAL_FILES = %w[
        .gem/credentials .local/share/gem/credentials .config/gem/credentials .bundle/config .netrc
      ].freeze

      # Sockets that would hand a check more than its own process: a
      # container runtime (root on the host), the system bus, systemd. Other
      # filesystem sockets stay reachable; ADR-010 and SECURITY.md say so.
      SOCKETS = %w[
        /run/docker.sock /var/run/docker.sock /run/containerd/containerd.sock /run/podman/podman.sock
        /run/dbus/system_bus_socket /var/run/dbus/system_bus_socket /run/systemd/private /run/snapd.socket
        /run/snapd-snap.socket
      ].freeze

      # A setup step that fails prints why, marked with the run's nonce, and
      # exits with SETUP_FAILED; the check never starts, and the run lacks
      # {Confinement.started_line}, so it reads as an error, not a failure.
      SETUP_FAILED = 125

      # Shell functions used by the setup script. `ro` re-mounts one mount
      # point read-only, repeating the flags the kernel locks on mounts
      # inherited from the host (it refuses a remount that would drop them).
      FUNCTIONS = <<~SH
        fail() { echo "reanimator-confinement[$nonce]: $*" >&2; exit 125; }
        ro() {
          f=ro
          for o in nosuid nodev noexec noatime nodiratime strictatime; do
            case ",$2," in *",$o,"*) f="$f,$o" ;; esac
          done
          mount -o "remount,bind,$f" "$1" 2>/dev/null || fail "could not make $1 read-only"
        }
        ro_at() {
          o=
          while read -r _ _ _ _ m p _; do [ "$(printf '%b' "$m")" = "$1" ] && o=$p; done < /proc/self/mountinfo
          ro "$1" "$o"
        }
      SH

      module_function

      def description
        "confined to its workspace by Linux namespaces, proven on this host: read-only system, home, credential " \
          "files and declared secrets hidden, private /tmp, no terminal, no capabilities, no process outlives its check"
      end

      # The argv placed in front of `sh -c <command>`.
      # @param workspace [String] the disposable copy, the one writable place
      # @param host [Hash] Reanimator's own environment, from which home, the
      #   toolchain and credential files are found. Never the check's: a
      #   contract may drop HOME or GEM_HOME from that, and a mask must not
      #   be something a contract can switch off.
      # @param secrets [Secrets]
      # @param limits [ResourceLimits]
      # @param net [Boolean] also deny network egress
      # @param nonce [String] marks the setup's own lines; see
      #   {Confinement.started_line}
      # @param keep [Array<String>, nil] directories under HOME to keep
      #   readable; by default the Ruby toolchain's
      def prefix(workspace:, secrets:, limits:, net:, host: CheckEnvironment.base, nonce: SecureRandom.hex(16), keep: nil)
        layout = layout(workspace: workspace, host: host, secrets: secrets, keep: keep || toolchain(host))
        [*UNSHARE, *(net ? ["--net"] : []), "sh", "-c", script(layout, limits, nonce: nonce), "reanimator-confine"]
      end

      # Where each mount goes, as real paths (mount follows links).
      def layout(workspace:, host:, secrets:, keep:)
        workspace = File.realpath(workspace)
        home = home_of(host)
        declared = secrets.expanded_paths(host["HOME"]).filter_map { |path| real(path) }
        covering, hidden = declared.partition { |path| inside?(workspace, path) }
        keep = keep.filter_map { |path| real(path) }
          .select { |path| home && inside?(path, home) && path != home }
          .reject { |path| hidden.any? { |secret| inside?(path, secret) } }
        {
          workspace: workspace,
          covering: covering,
          scratch: ["/tmp", "/var/tmp"].select { |dir| File.directory?(dir) },
          home: home,
          keep: outermost(keep),
          sealed: [runtime_dir].compact,
          hidden: (hidden + credential_files(host).filter_map { |path| real(path) } + sockets).uniq
        }
      end

      # The setup script, run as root in the outer namespace.
      def script(layout, limits, nonce: SecureRandom.hex(16))
        held = [layout[:workspace], *layout[:keep]]
        [
          "nonce=#{q nonce}",
          FUNCTIONS,
          *layout[:covering].map { |path| refuse_covering(path) },
          "[ -d #{STAGE} ] || fail 'there is no #{STAGE} to stage mounts in'",
          "mount -t proc proc /proc || fail 'could not mount /proc for the check'",
          "mount -t tmpfs -o mode=0700,size=1m reanimator-stage #{STAGE} || fail 'could not stage mounts'",
          make_scratch(limits[:memory_mb]),
          *held.each_with_index.map do |path, index|
            readonly = index.zero? ? "" : " && ro_at #{STAGE}/#{index}"
            "mkdir #{STAGE}/#{index} && mount --bind #{q path} #{STAGE}/#{index}#{readonly} || fail #{q("could not hold #{path}")}"
          end,
          "while read -r _ _ _ _ mp opts _; do",
          "  mp=$(printf '%b' \"$mp\")",
          "  case \"$mp\" in #{STAGE}|#{STAGE}/*|/proc|/proc/*) continue ;; esac",
          "  ro \"$mp\" \"$opts\"",
          "done < /proc/self/mountinfo",
          own_terminals,
          *layout[:scratch].map { |dir| scratch(dir, (dir == "/tmp") ? "tmp" : "var-tmp") },
          *layout[:sealed].map { |dir| tmpfs(dir, "ro,mode=0700,size=4k") },
          *(layout[:home] ? [scratch(layout[:home], "home")] : []),
          *held.each_with_index.drop(1).map { |path, index| move(index, path) },
          move(0, layout[:workspace]),
          *layout[:hidden].map { |path| hide(path) },
          "mount --bind #{SCRATCH}/shm #{STAGE} || fail 'could not mask #{STAGE}'",
          "cd #{q layout[:workspace]} || fail 'could not enter the workspace'",
          "command -v prlimit >/dev/null || fail 'prlimit is not installed'",
          "exec prlimit --nproc=#{limits[:processes]}:#{limits[:processes]} " \
            "unshare --user --mount --map-user=#{Process.uid} --map-group=#{Process.gid} -- " \
            "sh -c 'printf \"%s\\n\" \"$0\"; exec \"$@\"' #{q Confinement.started_line(nonce)} \"$@\""
        ].join("\n")
      end

      def tmpfs(dir, options)
        "mkdir -p #{q dir} && mount -t tmpfs -o #{options} tmpfs #{q dir} || fail #{q("could not mask #{dir}")}"
      end

      # A declared secret that holds the workspace cannot be hidden without
      # hiding the check, so the check does not start.
      def refuse_covering(path)
        "fail #{q("the declared secret #{path} holds the check's workspace, so it cannot be hidden without hiding the check")}"
      end

      # The one tmpfs, of the memory budget, that backs every private
      # writable directory, with a directory for each.
      def make_scratch(megabytes)
        "mkdir #{SCRATCH} && mount -t tmpfs -o mode=0755,nosuid,nodev,size=#{megabytes}m reanimator-scratch #{SCRATCH} && " \
          "mkdir -m 1777 #{SCRATCH}/tmp #{SCRATCH}/var-tmp #{SCRATCH}/shm && mkdir -m 0700 #{SCRATCH}/home " \
          "|| fail 'could not make scratch space'"
      end

      # A devpts instance of the check's own, so no terminal of the user's
      # is there to write to.
      def own_terminals
        "[ ! -d /dev/pts ] || { mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts /dev/pts && " \
          "mount --bind /dev/pts/ptmx /dev/ptmx; } || fail 'could not give the check terminals of its own'"
      end

      # Covers dir with its directory of the shared scratch tmpfs.
      def scratch(dir, name)
        "mkdir -p #{q dir} && mount --bind #{SCRATCH}/#{name} #{q dir} || fail #{q("could not mask #{dir}")}"
      end

      def move(index, path)
        "mkdir -p #{q path} && mount --move #{STAGE}/#{index} #{q path} || fail #{q("could not place #{path}")}"
      end

      # A path still visible is masked: a directory by an empty read-only
      # tmpfs, anything else by /dev/null, read-only and unopenable (nodev).
      # A path no longer visible is already hidden by an earlier mask.
      def hide(path)
        "if [ -d #{q path} ]; then mount -t tmpfs -o ro,mode=0555,size=4k tmpfs #{q path} || fail #{q("could not hide #{path}")}; " \
          "elif [ -e #{q path} ]; then { mount --bind /dev/null #{q path} && " \
          "mount -o remount,bind,ro,nosuid,nodev,noexec #{q path}; } || fail #{q("could not hide #{path}")}; fi"
      end

      # Directories a Ruby check needs that may live under $HOME: the running
      # Ruby, its gem directories, and the version manager behind a PATH
      # entry (rbenv's and asdf's shims call into their root). Only these are
      # bound back; ~/.gem/credentials and ~/.local/share/gem/credentials sit
      # beside the gem directories, not inside them, and stay hidden.
      def toolchain(env)
        path = env["PATH"].to_s.split(File::PATH_SEPARATOR).map do |dir|
          (File.basename(dir) == "shims") ? File.dirname(dir) : dir
        end
        [RbConfig::CONFIG["prefix"], *Gem.path, env["GEM_HOME"], *env["GEM_PATH"].to_s.split(File::PATH_SEPARATOR),
          env["BUNDLE_PATH"], env["RBENV_ROOT"], env["RUBY_ROOT"], *path].compact.reject(&:empty?)
      end

      def home_of(env)
        home = real(env["HOME"].to_s)
        home if home && home != "/" && File.directory?(home)
      end

      def runtime_dir
        dir = "/run/user/#{Process.uid}"
        dir if File.directory?(dir)
      end

      def sockets = SOCKETS.filter_map { |path| real(path) }.uniq

      # Where the check's home and Rubygems keep credentials.
      def credential_files(env)
        home = env["HOME"].to_s
        listed = home.empty? ? [] : CREDENTIAL_FILES.map { |file| File.join(home, file) }
        gem_home = env["GEM_HOME"].to_s
        listed << File.join(gem_home, "credentials") unless gem_home.empty?
        listed.uniq
      end

      def real(path)
        return unless path.start_with?("/")

        File.realpath(path)
      rescue SystemCallError
        nil
      end

      def inside?(path, dir) = path == dir || path.start_with?(dir.end_with?("/") ? dir : "#{dir}/")

      # Drops a directory already covered by another in the list.
      def outermost(paths)
        paths.uniq.sort.each_with_object([]) do |path, kept|
          kept << path unless kept.any? { |outer| inside?(path, outer) }
        end
      end

      def q(text) = Shellwords.escape(text)

      # Why confinement is not proven on this host, or nil when every
      # property held. See {Probe}.
      def unproven(net:)
        return "no Linux namespaces on #{RUBY_PLATFORM}" unless RUBY_PLATFORM.include?("linux")

        Probe.new(self, net: net).failure
      end
    end
  end
end
