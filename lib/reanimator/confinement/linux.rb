# frozen_string_literal: true

require "etc"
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
    # - every Bundler config file Reanimator can locate - $BUNDLE_APP_CONFIG,
    #   the user's, and each in the checkout the workspace was copied from -
    #   replaced by a read-only copy with only its settings ({BundlerConfig});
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
      # directories are bound back: Rubygems' API keys and netrc. Bundler's
      # config files hold settings a check does need beside source
      # credentials, so they are filtered instead ({bundler_configs}).
      CREDENTIAL_FILES = %w[
        .gem/credentials .local/share/gem/credentials .config/gem/credentials .netrc
      ].freeze

      # Sockets that would hand a check more than its own process: a
      # container runtime (root on the host), the system bus, systemd. Other
      # filesystem sockets stay reachable; ADR-010 and SECURITY.md say so.
      SOCKETS = %w[
        /run/docker.sock /var/run/docker.sock /run/containerd/containerd.sock /run/podman/podman.sock
        /run/dbus/system_bus_socket /var/run/dbus/system_bus_socket /run/systemd/private /run/snapd.socket
        /run/snapd-snap.socket
      ].freeze

      # /dev and /proc, which the setup mounts over and the check needs.
      SYSTEM = %w[/dev /proc].freeze

      # The programs the setup runs.
      TOOLS = %w[sh mount mkdir touch ln prlimit unshare].freeze

      # The devices a check is given, bound from the host's: nothing that
      # reaches a disk, a console or another terminal, whatever groups the
      # user is in. Like bubblewrap's --dev.
      DEVICES = %w[null zero full random urandom tty].freeze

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
          mount --options-source disable -o "remount,bind,$f" "$1" 2>/dev/null || fail "could not make $1 read-only"
        }
        filter_into() {
          n=$1 f=$2; shift 2
          [ -e "$f" ] || return 0
          { : > #{STAGE}/bundler-config-$n && { [ $# -eq 0 ] || printf '%s\\n' "$@" > #{STAGE}/bundler-config-$n; } &&
            mount --bind #{STAGE}/bundler-config-$n "$f" &&
            mount --options-source disable -o remount,bind,ro,nosuid,nodev,noexec "$f"; } ||
            fail "could not leave the credentials out of $f"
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
          "files and declared secrets hidden, private /tmp, only basic devices, no terminal, no capabilities, no process " \
          "outlives its check or Reanimator"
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
      # @param origin [String, nil] the checkout the workspace was copied
      #   from, whose Bundler config files are filtered too
      def prefix(workspace:, secrets:, limits:, net:, host: CheckEnvironment.base, nonce: SecureRandom.hex(16), keep: nil,
        origin: nil)
        layout = layout(workspace: workspace, host: host, secrets: secrets, keep: keep || toolchain(host), origin: origin)
        [*UNSHARE, *(net ? ["--net"] : []), "sh", "-c", script(layout, limits, nonce: nonce), "reanimator-confine"]
      end

      # Where each mount goes, as real paths (mount follows links).
      def layout(workspace:, host:, secrets:, keep:, origin: nil)
        workspace = File.realpath(workspace)
        homes = homes(host)
        declared = secrets.expanded_paths(host["HOME"] || homes.first).filter_map { |path| real(path) }
        needed, declared = declared.partition { |path| needs(path) }
        covering, hidden = declared.partition { |path| inside?(workspace, path) }
        keep = keep.filter_map { |path| real(path) }
          .select { |path| homes.any? { |home| inside?(path, home) && path != home } }
          .reject { |path| hidden.any? { |secret| inside?(path, secret) } }
        filtered, unreadable = bundler_masks(host, homes, origin)
        {
          workspace: workspace,
          covering: covering,
          needed: needed.map { |path| [path, needs(path)] },
          scratch: ["/tmp", "/var/tmp"].select { |dir| File.directory?(dir) },
          homes: homes,
          keep: outermost(keep),
          sealed: [runtime_dir].compact,
          filtered: filtered,
          hidden: (hidden + credential_files(host, homes).filter_map { |path| real(path) } + unreadable + sockets).uniq
        }
      end

      # The setup script, run as root in the outer namespace.
      def script(layout, limits, nonce: SecureRandom.hex(16))
        held = [layout[:workspace], *layout[:keep]]
        [
          "nonce=#{q nonce}",
          FUNCTIONS,
          *layout[:covering].map { |path| refuse_covering(path) },
          *layout[:needed].map { |path, what| refuse_needed(path, what) },
          *(layout[:homes].empty? ? ["fail 'no home directory could be identified to hide'"] : []),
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
          # A mount point that is no longer there is under another mount
          # and out of reach (inside a confined check, the host's /dev/mqueue
          # under the check's own /dev).
          "  [ -e \"$mp\" ] || continue",
          "  ro \"$mp\" \"$opts\"",
          "done < /proc/self/mountinfo",
          *layout[:scratch].map { |dir| scratch(dir, (dir == "/tmp") ? "tmp" : "var-tmp") },
          *layout[:sealed].map { |dir| tmpfs(dir, "ro,mode=0700,size=4k") },
          *layout[:homes].map { |home| scratch(home, "home") },
          *held.each_with_index.drop(1).map { |path, index| move(index, path) },
          move(0, layout[:workspace]),
          *layout.fetch(:filtered, []).each_with_index.map { |(path, text), index| filter_into(index, path, text) },
          *layout[:hidden].map { |path| hide(path) },
          "command -v prlimit >/dev/null || fail 'prlimit is not installed'",
          *own_devices,
          "cd #{q layout[:workspace]} || fail 'could not enter the workspace'",
          *start_check(limits, nonce)
        ].join("\n")
      end

      # Drops to the invoking user in the inner namespace and starts the check.
      # The check runs as a child of a waiting shell, never as PID 1 of
      # the namespace: PID 1 drops signals it has no handler for, so
      # SIGXCPU would not end a CPU-bound check, nor a suite that
      # signals itself behave as it does anywhere else. That shell exits
      # with the check's status, so a check ended by a signal reads as
      # exit 128+n, which ResourceLimits#met_by expects.
      #
      # The started line reaches the waiting shell on descriptor 3, from
      # a here-document, and the shell closes it before the check runs, so
      # the nonce is not in /proc/1/cmdline or /proc/1/environ. It may still
      # be in the shell's memory, readable where ptrace_scope is 0, but by
      # then the line is printed; see Confinement.started_line.
      # The setup's own argv carried the nonce, but every exec in the
      # chain replaced it, and the outer unshare lives in the host's PID
      # namespace, out of the check's /proc.
      def start_check(limits, nonce)
        [
          "exec prlimit --nproc=#{limits[:processes]}:#{limits[:processes]} " \
            "unshare --user --mount --map-user=#{Process.uid} --map-group=#{Process.gid} -- " \
            "sh -c 'IFS= read -r started <&3; exec 3<&-; printf \"%s\\n\" \"$started\"; unset started; \"$@\"; exit $?' " \
            "reanimator-check \"$@\" 3<<'REANIMATOR_STARTED'",
          Confinement.started_line(nonce),
          "REANIMATOR_STARTED"
        ]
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

      # A secret the setup itself needs - a directory its tools are in, /dev
      # or /proc - would stop the setup partway with a misleading message, so
      # the check is stopped first, naming both.
      def refuse_needed(path, what)
        "fail #{q("the declared secret #{path} holds #{what}, which confinement itself needs, so it cannot be hidden")}"
      end

      # What a declared secret would take from the setup, or nil.
      def needs(path)
        SYSTEM.find { |dir| inside?(dir, path) || inside?(path, dir) } ||
          tool_dirs.find { |dir| inside?(dir, path) }
      end

      def tool_dirs
        TOOLS.filter_map do |tool|
          dir = ENV.fetch("PATH", "/usr/bin:/bin").split(File::PATH_SEPARATOR).find { |d| File.executable?(File.join(d, tool)) }
          dir && real(dir)
        end.uniq
      end

      # A /dev of the check's own: a small read-only tmpfs with those
      # devices, its own terminals (devpts), /dev/shm from the scratch space,
      # and the usual links. Built in the staging area, then moved over /dev,
      # which also hides the staging area itself.
      def own_devices
        dev = "#{STAGE}/dev"
        [
          "mkdir #{dev} && mount -t tmpfs -o mode=0755,nosuid,size=64k reanimator-dev #{dev} || fail 'could not make /dev'",
          "for d in #{DEVICES.join(" ")}; do touch #{dev}/$d && mount --bind /dev/$d #{dev}/$d || fail \"could not give the check /dev/$d\"; done",
          "mkdir #{dev}/pts #{dev}/shm && mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts #{dev}/pts && " \
            "ln -s pts/ptmx #{dev}/ptmx || fail 'could not give the check terminals of its own'",
          "mount --bind #{SCRATCH}/shm #{dev}/shm || fail 'could not give the check /dev/shm'",
          "ln -s /proc/self/fd #{dev}/fd && ln -s /proc/self/fd/0 #{dev}/stdin && ln -s /proc/self/fd/1 #{dev}/stdout && " \
            "ln -s /proc/self/fd/2 #{dev}/stderr || fail 'could not link /dev/fd'",
          "mount --options-source disable -o remount,bind,ro,nosuid #{dev} && mount --move #{dev} /dev || fail 'could not give the check its own /dev'"
        ]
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
          "mount --options-source disable -o remount,bind,ro,nosuid,nodev,noexec #{q path}; } || fail #{q("could not hide #{path}")}; fi"
      end

      # Covers a Bundler config file, where the check can see it, with a
      # read-only copy holding only the given settings, one argument a line.
      def filter_into(index, path, text)
        ["filter_into #{index} #{q path}", *text.lines.map { |line| q(line.chomp) }].join(" ")
      end

      # Directories a Ruby check needs that may live under $HOME, and only
      # these: the running Ruby's prefix, its gem directories (Gem.path,
      # GEM_HOME, GEM_PATH), BUNDLE_PATH, RBENV_ROOT and RUBY_ROOT, and the
      # root of a version manager behind a `shims` PATH entry (rbenv's and
      # asdf's shims call into it). Other PATH directories under home, such
      # as ~/bin, stay hidden. Known credential files inside these are masked
      # again ({credential_files}).
      def toolchain(env)
        shims = env["PATH"].to_s.split(File::PATH_SEPARATOR)
          .select { |dir| File.basename(dir) == "shims" }.map { |dir| File.dirname(dir) }
        [RbConfig::CONFIG["prefix"], *Gem.path, env["GEM_HOME"], *env["GEM_PATH"].to_s.split(File::PATH_SEPARATOR),
          env["BUNDLE_PATH"], env["RBENV_ROOT"], env["RUBY_ROOT"], *shims].compact.reject(&:empty?)
      end

      # Every home a check could find the user's files in: $HOME, and the
      # account's home from the password database, which a missing or wrong
      # HOME does not move. Empty only when neither names a directory, and
      # then the setup stops the check.
      def homes(env)
        account = begin
          Etc.getpwuid(Process.uid)&.dir
        rescue ArgumentError
          nil
        end
        [env["HOME"], account].filter_map { |dir| real(dir.to_s) }
          .select { |dir| dir != "/" && File.directory?(dir) }.uniq
      end

      def home_of(env) = homes(env).first

      def runtime_dir
        dir = "/run/user/#{Process.uid}"
        dir if File.directory?(dir)
      end

      def sockets = SOCKETS.filter_map { |path| real(path) }.uniq

      # Where each home and Rubygems keep credentials.
      def credential_files(env, homes = homes(env))
        listed = homes.flat_map { |home| CREDENTIAL_FILES.map { |file| File.join(home, file) } }
        gem_home = env["GEM_HOME"].to_s
        listed << File.join(gem_home, "credentials") unless gem_home.empty?
        listed.uniq
      end

      # Every Bundler config file Reanimator can locate from its own
      # environment: $BUNDLE_APP_CONFIG/config (the official ruby image sets
      # BUNDLE_APP_CONFIG=/usr/local/bundle, so `bundle config set --local`
      # writes there), the user's file under each home or where
      # BUNDLE_USER_CONFIG, BUNDLE_CONFIG or BUNDLE_USER_HOME put it, and each
      # `.bundle/config` in the checkout the workspace was copied from. The
      # copy's own were filtered as it was made ({Isolation.copy}).
      def bundler_configs(env, homes = homes(env), origin = nil)
        listed = []
        listed << File.join(env["BUNDLE_APP_CONFIG"], "config") if env["BUNDLE_APP_CONFIG"].to_s.start_with?("/")
        listed.concat(%w[BUNDLE_USER_CONFIG BUNDLE_CONFIG].map { |name| env[name].to_s })
        listed << File.join(env["BUNDLE_USER_HOME"], "config") unless env["BUNDLE_USER_HOME"].to_s.empty?
        listed.concat(homes.map { |home| File.join(home, ".bundle/config") })
        listed.concat(BundlerConfig.under(origin)) if origin && File.directory?(origin)
        listed.filter_map { |path| real(path) }.uniq
      end

      # Each Bundler config file paired with the settings it keeps, and the
      # paths of those that cannot be read, which are hidden whole.
      # @return [Array(Array<Array(String, String)>, Array<String>)]
      def bundler_masks(env, homes, origin)
        filtered, unreadable = bundler_configs(env, homes, origin).map { |path| [path, settings_of(path)] }
          .partition { |_, text| text }
        [filtered, unreadable.map(&:first)]
      end

      # A Bundler config file's settings without its credentials, or nil when
      # Reanimator cannot read it to tell them apart, and it is hidden whole.
      def settings_of(path)
        return unless File.file?(path)

        BundlerConfig.filter(File.read(path)).text
      rescue SystemCallError, IOError
        nil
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
