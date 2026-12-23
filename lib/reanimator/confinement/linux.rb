# frozen_string_literal: true

require "etc"
require "rbconfig"
require "securerandom"
require "shellwords"
require "tmpdir"
require "fileutils"
require "rubygems/config_file"

module Reanimator
  module Confinement
    # Confines a check with unprivileged Linux namespaces (ADR-010), the same
    # `unshare` that {EgressControl} uses for the network.
    #
    # An outer user namespace, in which the setup is root, builds the check's
    # view of the filesystem in its own mount namespace:
    #
    # - every mount re-mounted read-only;
    # - the disposable copy bind-mounted read-write at the checkout's own
    #   path, covering it: the check runs there, so every path that names the
    #   checkout (a Bundler config's, direnv's GEM_HOME, a venv's scripts)
    #   leads into the copy, and the original, with the untracked configs and
    #   caches the copy was filtered of, is out of reach;
    # - /tmp, /var/tmp, /dev/shm and $HOME replaced by directories of one
    #   private scratch tmpfs, sized by the memory limit and shared, so the
    #   four together hold no more than that;
    # - the Ruby, gem and Bundler directories under $HOME bound back
    #   read-only so `bundle exec` works, with known credential files in
    #   them masked again;
    # - every Bundler and RubyGems file Reanimator can locate from its own
    #   environment that may hold a credential - Bundler's config files, its
    #   cached git sources, gemrc - replaced by a read-only copy without it
    #   ({BundlerConfig}), written outside the argument list;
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
      UNSHARE = %w[--user --map-root-user --mount --pid --ipc --fork --kill-child].freeze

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

      # Where a version manager keeps its Rubies, under its root: rbenv, and
      # asdf and mise.
      RUBY_INSTALLS = %w[versions/* installs/ruby/*].freeze

      # Marks the environment {Probe} plans from, which holds nothing a
      # repository could have chosen.
      PROOF = "REANIMATOR_PROOF"

      # What a check is shown in place of a gemrc.
      EMPTY_GEMRC = "--- {}\n"

      # The longest setup script passed as one argument (MAX_ARG_STRLEN is
      # 128 KiB), with room to spare.
      MAX_SCRIPT = 120 * 1024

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

      # Where the system keeps programs and what they load.
      PROGRAMS = %w[/usr/bin /usr/sbin /usr/lib /usr/lib64 /usr/libexec /bin /sbin /lib /lib64].freeze

      # The programs the setup runs, found only in root-owned system
      # directories ({SystemTools}), never through the PATH a check is given:
      # a relative entry there leads into the repository.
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
        hide_at() {
          if [ -d "$1" ]; then mount -t tmpfs -o ro,mode=0555,size=4k tmpfs "$1"
          else mount --bind /dev/null "$1" && mount --options-source disable -o remount,bind,ro,nosuid,nodev,noexec "$1"; fi ||
            fail "could not hide $1"
        }
        mask_all() {
          tab=$(printf '\\t')
          while IFS=$tab read -r n f; do
            case "$f" in *\\\\*) f=$(printf '%b.' "$f"); f=${f%.} ;; esac
            [ -e "$f" ] || continue
            if [ "$n" = - ]; then hide_at "$f"; continue; fi
            { mount --bind #{STAGE}/filtered/"$n" "$f" &&
              mount --options-source disable -o remount,bind,ro,nosuid,nodev,noexec "$f"; } ||
              fail "could not leave the credentials out of $f"
          done < #{STAGE}/filtered/"$1"
        }
        ro_at() {
          o=
          while read -r _ _ _ _ m p _; do [ "$(printf '%b' "$m")" = "$1" ] && o=$p; done < /proc/self/mountinfo
          ro "$1" "$o"
        }
      SH

      module_function

      def here? = RUBY_PLATFORM.include?("linux")

      def description
        "confined to its workspace by Linux namespaces, proven on this host: read-only system, a copy in the " \
          "checkout's place, the rest of home and declared secrets hidden, the Bundler and RubyGems credentials Reanimator can locate from its " \
          "environment and the repository left out, private /tmp, only basic devices, no terminal, no capabilities, " \
          "no process outlives its check or Reanimator"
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
      #   from, at whose path the check finds the workspace
      # @param filtered_dir [String, nil] an empty directory of Reanimator's
      #   own, outside the workspace, for the filtered copies; the caller
      #   removes it once the check has ended. Without one, a directory is
      #   made and removed when Reanimator exits.
      def prefix(workspace:, secrets:, limits:, net:, host: CheckEnvironment.base, nonce: SecureRandom.hex(16), keep: nil,
        origin: nil, filtered_dir: nil)
        layout = layout(workspace: workspace, host: host, secrets: secrets, keep: keep || toolchain(host), origin: origin)
        layout[:staged] = stage(layout, filtered_dir)
        [tool("unshare"), *UNSHARE, *(net ? ["--net"] : []), tool("sh"), "-c",
          bounded(script(layout, limits, nonce: nonce), nonce), "reanimator-confine"]
      end

      # The kernel takes no single argument over MAX_ARG_STRLEN (128 KiB). A
      # setup that would not fit stops the check, saying why, instead of
      # failing to start with "Argument list too long".
      def bounded(script, nonce)
        return script if script.bytesize <= MAX_SCRIPT

        "#{search_path}\nnonce=#{q nonce}\n#{FUNCTIONS}\nfail #{q("the confinement setup is #{script.bytesize} bytes, more than the " \
          "#{MAX_SCRIPT} one argument can hold; declare fewer secret paths")}"
      end

      # Writes each filtered copy into the directory, with two manifests: of
      # what is masked before the workspace is put in its place, and of what
      # is masked inside it, after. Each says where a filtered copy goes, or
      # that a path is hidden, so neither a file's text nor the number of
      # files passes through the argument list.
      # @return [String] the directory
      def stage(layout, dir)
        dir ||= Dir.mktmpdir("reanimator-filtered", temporary_directory).tap { |made| at_exit { FileUtils.remove_entry(made, true) } }
        masks = layout[:filtered].each_with_index.map do |(path, text), index|
          File.write(File.join(dir, index.to_s), text)
          [index.to_s, path]
        end
        masks += layout[:hidden].map { |path| ["-", path] }
        inside, before = masks.partition { |_, path| inside?(path, layout[:place]) }
        {"before" => before, "inside" => inside}.each do |name, entries|
          File.write(File.join(dir, name), entries.map { |kind, path| "#{kind}\t#{line(path)}\n".b }.join)
        end
        File.realpath(dir)
      end

      # A path on one line of a manifest, as `printf %b` reads it back.
      def line(path) = path.b.gsub(/[\\\t\n]/n) { |byte| format("\\0%03o", byte.ord) }

      # Where each mount goes, as real paths (mount follows links).
      def layout(workspace:, host:, secrets:, keep:, origin: nil)
        workspace = File.realpath(workspace)
        homes = homes(host)
        origin = real(origin.to_s)
        place = origin || workspace
        home = host["HOME"].to_s.empty? ? homes.first : host["HOME"]
        declared = secrets.expanded_paths(home).filter_map { |path| real(path) }
        needed, declared = declared.partition { |path| needs(path) }
        covering, hidden = declared.partition { |path| inside?(workspace, path) || path == place }
        around, hidden = hidden.partition { |path| inside?(place, path) }
        keep = kept(keep, origin: origin, homes: homes, secrets: hidden + around)
        # Sealed before the copy is in its place, unless that is in it.
        sealed, open = [runtime_dir].compact.partition { |dir| !inside?(place, dir) }
        holding = (origin && inside?(workspace, origin)) ? origin : nil
        # A checkout that holds the workspace stops the check, so it is not
        # searched (it could be all of /tmp).
        filtered, unreadable = credential_masks(host, (origin unless holding))
        located = files(credential_files(host)) + unreadable
        # The copy stands in the checkout's place, filtered as it was made:
        # what was located in the checkout is not there to be masked, and how
        # much of it there is would be the repository's to choose.
        filtered, located = [filtered, located].map { |list| list.reject { |path, _| origin && inside?(path, origin) } }
        {
          workspace: workspace,
          place: place,
          covering: covering,
          around: outermost(around + open.reject { |dir| dir == place }),
          needed: needed.map { |path| [path, needs(path)] },
          scratch: ["/tmp", "/var/tmp"].select { |dir| File.directory?(dir) },
          homes: homes,
          keep: outermost(keep),
          sealed: sealed,
          unsearched: holding ? [] : installs(host, origin).select { |_, dirs| dirs.nil? }.keys,
          filtered: filtered,
          holding: holding,
          misplaced: (needs(origin) if origin && !(inside?(origin, STAGE) && origin != STAGE)),
          hidden: (hidden + located + sockets).uniq
        }
      end

      # The toolchain directories bound back under a home: none the
      # repository chose, nor what one of those leads to by any other name,
      # nor any in a declared secret. {reaches?} asks the same.
      # @param dirs [Array<String>] as written, see {toolchain}
      # @param secrets [Array<String>] real paths
      # @return [Array<String>] real paths
      def kept(dirs, origin:, homes:, secrets: [])
        dirs = dirs.filter_map { |path| expanded(path) }
        chosen, dirs = dirs.partition { |path| origin && chosen_by_repository?(path, origin) }
        chosen = chosen.filter_map { |path| real(path) }
        dirs.filter_map { |path| real(path) }.reject { |path| (chosen + secrets).any? { |dir| inside?(path, dir) } }
          .select { |path| homes.any? { |home| inside?(path, home) && path != home } }
      end

      # Whether a toolchain path is one the repository could have pointed
      # elsewhere: it passes through the checkout, whose links are the
      # repository's, or through a link in another repository of this run
      # (around it, or beside it in a portfolio), wherever that ends. A link
      # to the repository, which is not in it, is the user's. The checkout's
      # own directories are in the copy, so nothing is lost.
      def chosen_by_repository?(path, origin)
        steps = steps(File.expand_path(path))
        return true if steps.any? { |step| Git.held?(step, [origin]) }

        holders = steps.select { |step| File.symlink?(step) }.map { |link| File.dirname(link) }
        Git.repositories(origin).any? { |tree| holders.any? { |dir| Git.held?(dir, [tree]) } }
      rescue SystemCallError, ArgumentError
        true
      end

      # Every directory a path passes through, link by link, to where it ends.
      # @raise [Errno::ELOOP]
      def steps(path)
        rest = path.split("/").reject(&:empty?)
        seen = ["/"]
        links = 0
        while (name = rest.shift)
          next seen << File.dirname(seen.last) if name == ".."
          next if name == "."

          seen << File.join(seen.last, name)
          next unless File.symlink?(seen.last)
          raise Errno::ELOOP, path if (links += 1) > 40

          target = File.readlink(seen.last)
          rest = target.split("/").reject(&:empty?) + rest
          seen << (target.start_with?("/") ? "/" : File.dirname(seen.last))
        end
        seen
      end

      # The setup script, run as root in the outer namespace.
      def script(layout, limits, nonce: SecureRandom.hex(16))
        held = [layout[:workspace], *layout[:keep]]
        place = layout[:place] || layout[:workspace]
        staged = layout[:staged]
        around = layout[:around].to_a
        in_shm = inside?(place, STAGE) && place != STAGE
        [
          search_path,
          "nonce=#{q nonce}",
          FUNCTIONS,
          *layout[:covering].map { |path| refuse_covering(path) },
          *layout[:needed].map { |path, what| refuse_needed(path, what) },
          *(layout[:homes].empty? ? ["fail 'no home directory could be identified to hide'"] : []),
          *(layout[:holding] ? [refuse_holding(layout[:holding])] : []),
          *layout[:unsearched].to_a.first(1).map { |path| refuse_unsearched(path) },
          *(layout[:misplaced] ? [refuse_misplaced(place, layout[:misplaced])] : []),
          "[ -d #{STAGE} ] || fail 'there is no #{STAGE} to stage mounts in'",
          "mount -t proc proc /proc || fail 'could not mount /proc for the check'",
          "mount -t tmpfs -o mode=0700,size=1m reanimator-stage #{STAGE} || fail 'could not stage mounts'",
          make_scratch(limits[:memory_mb]),
          *(staged ? ["mkdir #{STAGE}/filtered && mount --bind #{q staged} #{STAGE}/filtered " \
            "|| fail 'could not hold the filtered credential files'"] : []),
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
          *(staged ? ["mask_all before"] : []),
          *around.map { |path| tmpfs(path, "mode=0555,size=64k") },
          *(if in_shm
              []
            else
              [move(0, place), *(staged ? ["mask_all inside"] : [])]
            end),
          *around.map { |path| "mount --options-source disable -o remount,bind,ro #{q path} || fail #{q("could not seal #{path}")}" },
          *own_devices(in_shm && place),
          "cd #{q place} || fail 'could not enter the workspace'",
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
          "PATH=$check_path exec #{q tool("prlimit")} --nproc=#{limits[:processes]}:#{limits[:processes]} " \
            "#{q tool("unshare")} --user --mount --map-user=#{Process.uid} --map-group=#{Process.gid} -- " \
            "#{q tool("sh")} -c 'IFS= read -r started <&3; exec 3<&-; printf \"%s\\n\" \"$started\"; unset started; \"$@\"; exit $?' " \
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

      # Whether a path is part of what the setup and every program run on: a
      # device, a program or a library. A distribution's gems, and what
      # Bundler caches beside them, are in /usr/lib too, and are not.
      def system?(path)
        return true if SYSTEM.any? { |dir| inside?(path, dir) }

        (PROGRAMS.filter_map { |dir| real(dir) } + tool_dirs).any? { |dir| inside?(path, dir) } &&
          (File.executable?(path) || File.basename(path).b.match?(/\.so(\.|\z)/n))
      end

      # Where a check finds what a link leads to, if it does: not in a
      # directory the setup replaces, nor in the hidden home outside what is
      # {kept}, nor in a declared secret. The checkout's own places are in the
      # copy.
      # @param path [String] a real path
      def reaches?(path, origin, env = CheckEnvironment.base, secrets: Secrets.none)
        origin = real(origin) || origin
        return true if inside?(path, origin)

        homes = homes(env)
        declared = secrets.expanded_paths(env["HOME"].to_s.empty? ? homes.first : env["HOME"]).filter_map { |secret| real(secret) }
        return false if declared.any? { |secret| inside?(path, secret) }
        if homes.any? { |home| inside?(path, home) }
          return kept(toolchain(env), origin: origin, homes: homes, secrets: declared).any? { |dir| inside?(path, dir) }
        end

        %w[/tmp /var/tmp /dev/shm].filter_map { |dir| real(dir) }.none? { |dir| inside?(path, dir) }
      end

      # Where the setup's own files and the proof's are made: never where
      # TMPDIR says, which may name a place in the checkout, or under /dev,
      # which the setup replaces.
      def temporary_directory = %w[/tmp /var/tmp].find { |dir| File.directory?(dir) && File.writable?(dir) } || "/tmp"

      # What a declared secret would take from the setup, or nil.
      def needs(path)
        SYSTEM.find { |dir| inside?(dir, path) || inside?(path, dir) } ||
          tool_dirs.find { |dir| inside?(dir, path) }
      end

      def tool_dirs = TOOLS.filter_map { |name| SystemTools.path(name) }.filter_map { |path| real(File.dirname(path)) }.uniq

      # A tool's path in a trusted system directory. The probe refuses
      # confinement without each ({missing_tools}); a plan made anyway names
      # a path that does not exist, so the setup fails rather than search
      # PATH.
      def tool(name) = SystemTools.path(name) || "/reanimator-not-installed/#{name}"

      # The setup's own PATH: the trusted system directories, never the
      # check's, which is kept to give back to the check.
      def search_path = "check_path=$PATH\nPATH=#{q SystemTools.search_path}"

      def missing_tools = TOOLS.reject { |name| SystemTools.path(name) }

      # A /dev of the check's own: a small read-only tmpfs with those
      # devices, its own terminals (devpts), /dev/shm from the scratch space,
      # and the usual links. Built in the staging area, then moved over /dev,
      # which also hides the staging area itself. A checkout under /dev/shm
      # gets its copy there while that is being built.
      def own_devices(place = nil)
        dev = "#{STAGE}/dev"
        [
          "mkdir #{dev} && mount -t tmpfs -o mode=0755,nosuid,size=64k reanimator-dev #{dev} || fail 'could not make /dev'",
          "for d in #{DEVICES.join(" ")}; do touch #{dev}/$d && mount --bind /dev/$d #{dev}/$d || fail \"could not give the check /dev/$d\"; done",
          "mkdir #{dev}/pts #{dev}/shm && mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts #{dev}/pts && " \
            "ln -s pts/ptmx #{dev}/ptmx || fail 'could not give the check terminals of its own'",
          "mount --bind #{SCRATCH}/shm #{dev}/shm || fail 'could not give the check /dev/shm'",
          *(place ? [move(0, "#{dev}#{place.delete_prefix("/dev")}")] : []),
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

      # Checks run in a copy, so a checkout that holds the workspace means
      # the check would run in the original; it does not start.
      def refuse_holding(path)
        "fail #{q("the checkout #{path} holds the check's workspace; checks run in a disposable copy of it")}"
      end

      # Where Bundler installs may hold the credentials it fetched with. A
      # config that cannot be read for that is not one that names nothing.
      def refuse_unsearched(path)
        "fail #{q("the Bundler config #{path} cannot be read, is over 1 MiB, or names over #{BundlerConfig::MAX_PLACES} install paths, " \
          "so the credentials Bundler left where it installs cannot be found")}"
      end

      # The copy is mounted over the checkout, so a checkout that holds what
      # the setup or the check needs cannot be covered.
      def refuse_misplaced(path, what)
        "fail #{q("the checkout #{path} holds #{what}, which confinement itself needs, so the copy cannot take its place")}"
      end

      # Directories a Ruby check needs that may live under $HOME, and only
      # these: the running Ruby's prefix, its gem directories ({gem_path}),
      # BUNDLE_PATH, RBENV_ROOT and RUBY_ROOT, and the root of a version
      # manager behind a `shims` PATH entry (rbenv's and asdf's shims call
      # into it). Other PATH directories under home, such as ~/bin, stay
      # hidden. Known credential files inside these are masked again
      # ({credential_files}).
      # @return [Array<String>] as written, for {kept} to judge
      def toolchain(env)
        [RbConfig::CONFIG["prefix"], *gem_path(env), env["BUNDLE_PATH"], env["RUBY_ROOT"], *manager_roots(env)].compact.uniq
      end

      # Where RubyGems looks for gems: what the environment names, what this
      # process's own does, which `bundle exec` has pointed at the bundle a
      # check needs too, and the defaults, one of which follows HOME and
      # XDG_DATA_HOME. Every one is as written. Never Gem.path, Gem.dir or
      # Gem::PathSupport: they resolve links, and a resolved path no longer
      # says that it went through the repository.
      #
      # For the proof, only this Ruby's own: the rest is read from this
      # process, whatever `env` holds, and may lead into the repository.
      def gem_path(env)
        return [Gem.default_dir] if env.key?(PROOF)

        [env, ENV].flat_map { |from| [from["GEM_HOME"], *CheckEnvironment.entries(from["GEM_PATH"])] }
          .concat(Gem.default_path).filter_map { |path| expanded(path) }.uniq
      end

      # The roots of version managers: RBENV_ROOT, and what stands above a
      # `shims` PATH entry.
      def manager_roots(env)
        shims = CheckEnvironment.entries(env["PATH"]).select { |dir| File.basename(dir) == "shims" }
        [env["RBENV_ROOT"], *shims.map { |dir| File.dirname(dir) }].filter_map { |dir| expanded(dir) }.uniq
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

      # The homes searched for credential files. None for the proof: a file
      # there may be the user's own link into a repository of dotfiles, or the
      # home may be one, and what it leads to is then the repository's to
      # choose. {Probe} plants its own.
      def searched_homes(env) = env.key?(PROOF) ? [] : homes(env)

      # Those of these names that can be a file with a credential in it: not
      # a directory, nor a system program or library, though a link can lead
      # to one. Masking either would take from the setup what it needs.
      # @return [Array<String>] real paths
      def files(paths) = paths.filter_map { |path| real(path) }.uniq.reject { |path| File.directory?(path) || system?(path) }

      def runtime_dir
        dir = "/run/user/#{Process.uid}"
        dir if File.directory?(dir)
      end

      def sockets = SOCKETS.filter_map { |path| real(path) }.uniq

      # Where each home and Rubygems keep credentials.
      def credential_files(env, homes = searched_homes(env))
        listed = homes.flat_map { |home| CREDENTIAL_FILES.map { |file| File.join(home, file) } }
        listed << File.join(expanded(env["GEM_HOME"]), "credentials") if expanded(env["GEM_HOME"])
        listed << File.join(expanded(env["XDG_DATA_HOME"]), "gem", "credentials") if expanded(env["XDG_DATA_HOME"])
        listed.uniq
      end

      # Every Bundler config file Reanimator can locate from its own
      # environment, read as Bundler reads them: $BUNDLE_APP_CONFIG/config
      # (the official ruby image sets BUNDLE_APP_CONFIG=/usr/local/bundle, so
      # `bundle config set --local` writes there; a relative one is read
      # against the directory Reanimator runs in), the user's file under
      # each home or where BUNDLE_CONFIG, BUNDLE_USER_CONFIG or
      # BUNDLE_USER_HOME put it (relative ones, too, against that
      # directory), and $GEM_HOME/config, where the official image's
      # BUNDLE_APP_CONFIG points, so it is covered even with that unset. The
      # copy's own were filtered as it was made
      # ({Isolation.copy}), and the original checkout is hidden whole.
      def bundler_configs(env, homes = searched_homes(env), origin: nil)
        listed = []
        listed << File.join(expanded(env["BUNDLE_APP_CONFIG"]), "config") if expanded(env["BUNDLE_APP_CONFIG"])
        listed.concat(%w[BUNDLE_CONFIG BUNDLE_USER_CONFIG].filter_map { |name| expanded(env[name]) })
        listed << File.join(expanded(env["BUNDLE_USER_HOME"]), "config") if expanded(env["BUNDLE_USER_HOME"])
        listed.concat(homes.map { |home| File.join(home, ".bundle/config") })
        listed << File.join(expanded(env["GEM_HOME"]), "config") if expanded(env["GEM_HOME"])
        listed.concat(enclosing(origin).map { |dir| File.join(dir, ".bundle/config") } + linked_configs(origin, env)) if origin
        files(listed)
      end

      # The checkout's own configs that are really outside it, whether the
      # file is a link or its directory is: links that lead out are put back
      # in the copy, and what they lead to is masked as a located file is.
      def linked_configs(origin, env)
        BundlerConfig.under(origin, app_config: env["BUNDLE_APP_CONFIG"]).reject { |path| inside?(real(path) || origin, origin) } +
          links_out(origin).flat_map { |dir| BundlerConfig.configs_in(dir) }
      end

      # The directories outside the checkout that its links lead to.
      def links_out(origin)
        Isolation.links_in(origin).filter_map { |path| real(File.join(origin.b, path.b)) }.uniq
          .select { |path| File.directory?(path) && !inside?(path, origin) }
      end

      # The directories above a checkout, as far as the top of the outermost
      # work tree it belongs to, and the top of each: a package in a
      # monorepo, a linked worktree or a submodule is checked by itself, and
      # the rest of the repository stays visible.
      def enclosing(origin)
        tops = Git.work_trees(origin)
        above = [origin]
        above << File.dirname(above.last) until above.last == "/"
        outermost = above.rindex { |dir| tops.include?(dir) } || 0
        (above[1..outermost] + tops - [origin]).uniq
      end

      # The config of each repository a checkout belongs to, including the
      # one that linked worktrees share, and of every submodule and worktree
      # it holds: actions/checkout writes its token into each.
      def repository_configs(origin)
        Git.work_trees(origin).filter_map { |tree| Git.git_directory(tree) }.flat_map do |git|
          common = File.join(git, "commondir")
          shared = File.file?(common) ? File.expand_path(File.read(common, 4096).strip, git) : git
          [git, shared].uniq.flat_map do |dir|
            %w[config config.worktree].map { |name| File.join(dir, name) } + BundlerConfig.at(dir, "worktrees/*/config.worktree") +
              BundlerConfig.git_caches_under(File.join(dir, "modules"))
          end
        end.select { |path| File.file?(path) }.uniq
      rescue SystemCallError
        []
      end

      # RubyGems' config files, which may name a source with its password
      # (a `:sources:` URL with `user:token@` in it): the system-wide one (this
      # Ruby's, such as /usr/local/etc/gemrc, and /etc/gemrc, which a
      # distribution's Ruby reads), those
      # GEMRC lists, and the user's under each home and XDG_CONFIG_HOME, as
      # Gem::ConfigFile finds them.
      def gemrc_files(env, homes = searched_homes(env))
        listed = [Gem::ConfigFile::SYSTEM_WIDE_CONFIG_FILE, "/etc/gemrc"]
        listed.concat(CheckEnvironment.entries(env["GEMRC"]).filter_map { |path| expanded(path) })
        listed << File.join(expanded(env["XDG_CONFIG_HOME"]), "gem", "gemrc") if expanded(env["XDG_CONFIG_HOME"])
        listed.concat(homes.flat_map { |home| [File.join(home, ".gemrc"), File.join(home, ".config/gem/gemrc")] })
        listed.concat(installed_rubies(env).map { |ruby| File.join(ruby, "etc/gemrc") })
        files(listed)
      end

      # The config of every git source Bundler cached where Reanimator can
      # tell it installs or caches. The bare clone's `url` holds the
      # credential Bundler fetched it with.
      def git_caches(env, homes = searched_homes(env), origin: nil)
        dirs = gem_dirs(env) + configured_dirs(env, homes, origin) + user_cache_dirs(env, homes)
        cached = dirs.filter_map { |dir| real(dir.to_s) }.uniq.flat_map { |dir| BundlerConfig.git_caches_in(dir) }
        around = origin ? repository_configs(origin) + links_out(origin).flat_map { |dir| BundlerConfig.repositories_in(dir) } : []
        files(cached + around)
      end

      # The gem path, BUNDLE_PATH, and the gem directories of
      # every Ruby of a version manager whose root is bound back.
      def gem_dirs(env)
        [*gem_path(env), expanded(env["BUNDLE_PATH"]),
          *installed_rubies(env).flat_map { |ruby| BundlerConfig.at(ruby, "lib/ruby/gems/*") }]
      end

      # Where a located config file, or one of the checkout's own, has
      # Bundler install, and vendor/bundle beside each, the usual place,
      # which may be a link to somewhere shared. Bundler reads a relative
      # path from the directory with the Gemfile: the one that holds a
      # checkout's .bundle, and the checkout for a config kept elsewhere. A
      # path the checkout names is only filtered for what it holds, never
      # bound back. A BUNDLE_PATH in the environment is read from there
      # too, and from each directory above that may hold the Gemfile.
      def configured_dirs(env, homes, origin)
        path = env["BUNDLE_PATH"].to_s
        named = (origin && !path.empty?) ? [origin, *enclosing(origin)].filter_map { |root| BundlerConfig.expanded(path, root) } : []
        installs(env, origin, homes).flat_map { |path, dirs| dirs.to_a + roots(path, origin).map { |root| File.join(root, "vendor/bundle") } } +
          named + [origin && File.join(origin, "vendor/bundle")].compact
      end

      # Each of those configs, and the directories it has Bundler install in,
      # or nil where that cannot be told.
      # @return [Hash{String=>Array<String>, nil}]
      def installs(env, origin, homes = searched_homes(env))
        own = origin ? BundlerConfig.under(origin, app_config: env["BUNDLE_APP_CONFIG"]) : []
        (bundler_configs(env, homes, origin: origin) + own).uniq.to_h { |path| [path, BundlerConfig.install_paths(path, roots: roots(path, origin))] }
      end

      def roots(config, origin) = [origin, File.dirname(config, 2)].compact

      # Bundler's user cache, under each home, BUNDLE_USER_HOME or
      # BUNDLE_USER_CACHE.
      def user_cache_dirs(env, homes)
        [expanded(env["BUNDLE_USER_HOME"]), expanded(env["BUNDLE_USER_CACHE"]), expanded(env["BUNDLE_USER_PLUGIN"]),
          expanded(env["BUNDLE_APP_CONFIG"]), *homes.map { |home| File.join(home, ".bundle") }]
      end

      # Every Ruby installed under a version manager's root, which
      # {toolchain} binds back whole.
      def installed_rubies(env)
        manager_roots(env).flat_map { |root| RUBY_INSTALLS.flat_map { |place| BundlerConfig.at(root, place) } }
      end

      # Every file located from the environment, by what must be done with it.
      # @return [Hash{Symbol=>Array<String>}] real paths
      def located(env, origin: nil)
        {
          credentials: files(credential_files(env)),
          gemrc: gemrc_files(env),
          config: bundler_configs(env, origin: origin),
          git: git_caches(env, origin: origin)
        }
      end

      # Each such file paired with what the check is shown instead, and the
      # paths of those that cannot be read safely, which are hidden whole.
      # A gemrc is shown empty: a check runs with the network denied or
      # needs no gem source of the user's, and RubyGems reads an empty hash
      # without a warning.
      # @return [Array(Array<Array(String, String)>, Array<String>)]
      def credential_masks(env, origin = nil)
        planned = bundler_configs(env, origin: origin).map { |path| [path, BundlerConfig.read(path)&.text] } +
          git_caches(env, origin: origin).map { |path| [path, BundlerConfig.read_git(path)&.text] } +
          gemrc_files(env).map { |path| [path, File.file?(path) ? EMPTY_GEMRC : nil] }
        filtered, unreadable = planned.uniq(&:first).partition { |_, text| text }
        [filtered, unreadable.map(&:first)]
      end

      # Nil for one that is unset, or starts with the ~ of a user who does
      # not exist.
      def expanded(path)
        path.to_s.empty? ? nil : File.expand_path(path)
      rescue ArgumentError
        nil
      end

      def real(path)
        return unless path.start_with?("/")

        File.realpath(path)
      rescue SystemCallError
        nil
      end

      # As bytes, since a path need not be text.
      def inside?(path, dir) = path.b == dir.b || path.b.start_with?((dir.end_with?("/") ? dir : "#{dir}/").b)

      # Drops a directory already covered by another in the list.
      def outermost(paths)
        paths.uniq.sort.each_with_object([]) do |path, kept|
          kept << path unless kept.any? { |outer| inside?(path, outer) }
        end
      end

      # As bytes, since a path need not be text.
      def q(text) = Shellwords.escape(text.b).force_encoding(text.encoding)

      # Why confinement is not proven on this host, or nil when every
      # property held. See {Probe}.
      def unproven(net:)
        return "no Linux namespaces on #{RUBY_PLATFORM}" unless RUBY_PLATFORM.include?("linux")
        missing = missing_tools
        unless missing.empty?
          return "#{missing.join(", ")} not found in a root-owned system directory (#{SystemTools::DIRS.join(", ")}); " \
            "PATH is not searched"
        end

        Probe.new(self, net: net).failure
      end
    end
  end
end
