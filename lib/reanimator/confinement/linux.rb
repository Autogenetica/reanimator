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
    # - a private tmpfs on /tmp, /var/tmp and /dev/shm;
    # - $HOME masked by an empty tmpfs, with the Ruby, gem and Bundler
    #   directories under it bound back read-only so `bundle exec` works;
    # - the user's runtime directory and Docker's socket masked, since a
    #   socket on a read-only mount still accepts connections;
    # - each path the contract declares secret masked;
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

      # A setup step that fails prints this and exits with SETUP_FAILED, so
      # a check that never started reads as an error, not a failure.
      MARK = "reanimator-confinement:"
      SETUP_FAILED = 125

      # Shell functions used by the setup script. `ro` re-mounts one mount
      # point read-only, repeating the flags the kernel locks on mounts
      # inherited from the host (it refuses a remount that would drop them).
      FUNCTIONS = <<~SH
        fail() { echo "reanimator-confinement: $*" >&2; exit 125; }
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
        "confined to its workspace by Linux namespaces, proven on this host: read-only system, home and secrets " \
          "hidden, private /tmp, no process outlives its check"
      end

      # The argv placed in front of `sh -c <command>`.
      # @param workspace [String] the disposable copy, the one writable place
      # @param env [Hash] the check's environment (its HOME and PATH are read)
      # @param secrets [Secrets]
      # @param limits [ResourceLimits]
      # @param net [Boolean] also deny network egress
      # @param keep [Array<String>, nil] directories under HOME to keep
      #   readable; by default the Ruby toolchain's
      def prefix(workspace:, env:, secrets:, limits:, net:, keep: nil)
        layout = layout(workspace: workspace, env: env, secrets: secrets, keep: keep || toolchain(env))
        [*UNSHARE, *(net ? ["--net"] : []), "sh", "-c", script(layout, limits), "reanimator-confine"]
      end

      # Where each mount goes, as real paths (mount follows links).
      def layout(workspace:, env:, secrets:, keep:)
        workspace = File.realpath(workspace)
        home = home_of(env)
        hidden = secrets.expanded_paths(env["HOME"]).filter_map { |path| real(path) }
          .reject { |path| path == "/" || inside?(workspace, path) }
        keep = keep.filter_map { |path| real(path) }
          .select { |path| home && inside?(path, home) && path != home }
          .reject { |path| hidden.any? { |secret| inside?(path, secret) } }
        {
          workspace: workspace,
          scratch: ["/tmp", "/var/tmp"].select { |dir| File.directory?(dir) },
          home: home,
          keep: outermost(keep),
          sealed: [runtime_dir].compact,
          hidden: hidden + docker_sockets
        }
      end

      # The setup script, run as root in the outer namespace.
      def script(layout, limits)
        size = "#{limits[:memory_mb]}m"
        held = [layout[:workspace], *layout[:keep]]
        [
          FUNCTIONS,
          "[ -d #{STAGE} ] || fail 'there is no #{STAGE} to stage mounts in'",
          "mount -t proc proc /proc || fail 'could not mount /proc for the check'",
          "mount -t tmpfs -o mode=0700,size=1m reanimator-stage #{STAGE} || fail 'could not stage mounts'",
          *held.each_with_index.map do |path, index|
            readonly = index.zero? ? "" : " && ro_at #{STAGE}/#{index}"
            "mkdir #{STAGE}/#{index} && mount --bind #{q path} #{STAGE}/#{index}#{readonly} || fail #{q("could not hold #{path}")}"
          end,
          "while read -r _ _ _ _ mp opts _; do",
          "  mp=$(printf '%b' \"$mp\")",
          "  case \"$mp\" in #{STAGE}|#{STAGE}/*|/proc|/proc/*) continue ;; esac",
          "  ro \"$mp\" \"$opts\"",
          "done < /proc/self/mountinfo",
          *layout[:scratch].map { |dir| tmpfs(dir, "mode=1777,size=#{size}") },
          *layout[:sealed].map { |dir| tmpfs(dir, "ro,mode=0700,size=4k") },
          *(layout[:home] ? [tmpfs(layout[:home], "mode=0700,size=#{size}")] : []),
          *held.each_with_index.drop(1).map { |path, index| move(index, path) },
          move(0, layout[:workspace]),
          *layout[:hidden].map { |path| hide(path) },
          tmpfs(STAGE, "mode=1777,nosuid,nodev,size=#{size}"),
          "cd #{q layout[:workspace]} || fail 'could not enter the workspace'",
          "command -v prlimit >/dev/null || fail 'prlimit is not installed'",
          "exec prlimit --nproc=#{limits[:processes]}:#{limits[:processes]} " \
            "unshare --user --mount --map-user=#{Process.uid} --map-group=#{Process.gid} -- \"$@\""
        ].join("\n")
      end

      def tmpfs(dir, options)
        "mkdir -p #{q dir} && mount -t tmpfs -o #{options} tmpfs #{q dir} || fail #{q("could not mask #{dir}")}"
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

      def docker_sockets
        %w[/run/docker.sock /var/run/docker.sock].filter_map { |path| real(path) }.uniq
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
