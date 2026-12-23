# frozen_string_literal: true

require "fileutils"
require "pty"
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
      # - only the devices a check needs are in /dev;
      # - the real $HOME, and the account's home where it differs, are fresh
      #   tmpfs, and an entry of $HOME outside the
      #   toolchain is not visible (a home under /tmp would be hidden by the
      #   private /tmp alone, so a fake home could not prove the mask);
      # - the copy stands in the checkout's place, by its own file, the
      #   absence of the original's, and a mount exactly there (under /tmp
      #   alone, the private /tmp would hide the original too);
      # - no credential planted where Bundler and RubyGems keep one reaches
      #   the check: a `.bundle/config` in a hidden directory and a relative
      #   BUNDLE_APP_CONFIG in the copy, a cached git source's URL under its
      #   vendor/bundle, and a user config file, a user git cache, a gemrc and
      #   RubyGems' credentials named by Reanimator's environment - while each config keeps the
      #   setting `bundle exec` needs;
      # - a gemrc of the system's shows the check nothing;
      # - the running Ruby is usable, and its directory read-only;
      # - no terminal can be opened, and no terminal of the user's is there;
      # - a descriptor Reanimator holds open without close-on-exec is closed;
      # - the check's session keyring is not Reanimator's;
      # - the check holds no capabilities, and the process limit holds - it
      #   starts twice as many as a small limit allows and counts what runs,
      #   with shell builtins once the limit may be reached (a shell that
      #   gives up at a refused fork writes no count, which is the limit
      #   holding), since reading the limit proves nothing for root, whom the
      #   kernel exempts;
      # - /tmp is private both ways;
      # - a declared secret file and directory are hidden;
      # - a variable outside the allowlist is not passed;
      # - only the check's own processes are visible, under the process limit;
      # - neither the check nor a namespace it makes can lift a mask;
      # - with denied egress, only loopback exists;
      # - a background process does not outlive the check.
      #
      # The proof is of the host, so nothing a repository can choose may
      # change it: no check runs where it fails, or it runs unconfined where
      # the user allowed that. It is planned
      # from where the account's home is and what it plants itself, never from
      # the files in that home, which may be links into a repository of
      # dotfiles (a run masks those), nor from the
      # variables a run is planned from (GEM_HOME, GEMRC, ...), which may name
      # places in the checkout. What those lead to can stop a check's own
      # setup, and then the check is an error.
      class Probe
        PROVEN = "reanimator-probe: proven"
        SURVIVOR_DELAY = 1 # seconds the background process waits before writing
        PROCESSES = 16 # the probe's own process limit, small enough to run into
        TIMEOUT = 30
        # A setting the probe's planted Bundler config files must keep, and
        # the credential planted beside it.
        KEPT_SETTING = 'BUNDLE_PATH: "kept"'
        CREDENTIAL = "reanimator-probe-credential"
        APP_CONFIG = "ci-bundle"

        def initialize(backend, net:)
          @backend = backend
          @net = net
        end

        # @return [String, nil] the first property that did not hold
        def failure
          return "no home directory could be identified to hide" if Linux.homes(environment).empty?
          return "the kernel cannot be asked to end a check with Reanimator (prctl)" unless ParentDeath.number

          probe
        end

        private

        attr_reader :backend, :net

        def probe
          Dir.mktmpdir("reanimator-probe", Linux.temporary_directory) { |dir| run(dir) }
        rescue SystemCallError, IOError => e
          "the probe could not run (#{e.message})"
        end

        def run(dir)
          layout = build(dir).merge(filtered_dir: FileUtils.mkdir_p(File.join(dir, "filtered")).first)
          outside = "/tmp/reanimator-probe-outside-#{SecureRandom.hex(6)}"
          inside = "/tmp/reanimator-probe-inside-#{SecureRandom.hex(6)}"
          File.write(outside, "host")
          outcome = with_a_terminal_open do
            BoundedCommand.run(command(layout, outside: outside, inside: inside),
              chdir: layout[:workspace], timeout: TIMEOUT, env: environment, prefix: prefix(layout))
          end
          return explain(reason(outcome)) unless outcome.success? && outcome.output.include?(PROVEN)
          failure = crowded
          return explain(failure) if failure

          Kernel.sleep(SURVIVOR_DELAY + 0.5)
          return "a background process outlived its check" if File.exist?(File.join(layout[:workspace], "late"))
          return "/tmp was shared with the host" if File.exist?(inside)

          nil
        ensure
          FileUtils.rm_f([outside, inside].compact) if outside
        end

        # A terminal open on the host while the probe runs, so "no other
        # terminal is visible" is tested against one that exists.
        # A descriptor held open without close-on-exec, as one inherited from
        # the shell that started Reanimator would be, so "the check sees no
        # descriptor but its own" is tested against one that exists.
        def with_a_terminal_open
          PTY.open do |_primary, _replica|
            File.open(File::NULL, "w") do |held|
              held.close_on_exec = false
              @held = held.fileno
              yield
            end
          end
        end

        def build(dir)
          workspace = File.join(dir, "workspace")
          FileUtils.mkdir_p(File.join(workspace, "secret-dir"))
          File.write(File.join(workspace, "secret-file"), "token")
          File.write(File.join(workspace, "secret-dir", "credentials"), "token")
          workspace = File.realpath(workspace)
          plant_bundler(workspace)
          Isolation.filter_bundler_files(workspace, APP_CONFIG)
          host = plant_host(workspace)
          File.write(File.join(workspace, "git-caches"), Linux.git_caches(host).map { |path| "#{path}\n" }.join)
          {workspace: workspace, home_entry: home_entry, host: host}
        end

        # Where Bundler keeps a credential in a checkout: a `.bundle/config`
        # in a hidden directory, a relative BUNDLE_APP_CONFIG, and the URL of
        # a git source cached under vendor/bundle. Planted in the workspace
        # and filtered as a copy is.
        def plant_bundler(root)
          config = "---\n#{KEPT_SETTING}\nBUNDLE_PROBE__EXAMPLE: \"x:#{CREDENTIAL}\"\n"
          {".tools/.bundle/config" => config, "#{APP_CONFIG}/config" => config,
           "vendor/bundle/ruby/0/cache/bundler/git/probe-0/config" => git_config}.each do |path, text|
            FileUtils.mkdir_p(File.dirname(File.join(root, path)))
            File.write(File.join(root, path), text)
          end
        end

        def git_config = "[remote \"origin\"]\n\turl = https://x:#{CREDENTIAL}@probe.invalid/probe.git\n"

        # Files Reanimator's environment names: a user config, a user git
        # cache, a gemrc and RubyGems' credentials, each holding the credential.
        # @return [Hash] the environment the prefix is planned from
        def plant_host(workspace)
          files = {"user-config" => "---\n#{KEPT_SETTING}\nBUNDLE_PROBE__EXAMPLE: \"x:#{CREDENTIAL}\"\n",
                   "user-cache/git/probe-0/config" => git_config,
                   "data/gem/credentials" => ":rubygems_api_key: #{CREDENTIAL}\n",
                   "gemrc" => ":sources:\n- https://x:#{CREDENTIAL}@probe.invalid/\n"}
          files.each do |path, text|
            FileUtils.mkdir_p(File.dirname(File.join(workspace, path)))
            File.write(File.join(workspace, path), text)
          end
          own_environment.merge("BUNDLE_USER_CONFIG" => File.join(workspace, "user-config"),
            "BUNDLE_USER_CACHE" => File.join(workspace, "user-cache"), "GEMRC" => File.join(workspace, "gemrc"), "XDG_DATA_HOME" => File.join(workspace, "data"))
        end

        def environment
          @environment ||= CheckEnvironment.for(own_environment.merge("REANIMATOR_PROBE_SECRET" => "token"))
        end

        # The account's home, or HOME where the account has none; and only
        # the system's programs, so none of the repository's (a `$PWD/bin` in
        # PATH, a library RUBYOPT names) can answer for the probe.
        def own_environment
          home = Linux.homes({}).first || Linux.homes(CheckEnvironment.base).first
          {"PATH" => SystemTools.search_path, "HOME" => home, PROOF => "1"}.compact
        end

        # Something in the real home that the mask must hide: an entry that
        # neither is nor holds a toolchain directory. Nil when home holds
        # nothing else, and then there is nothing to hide.
        def home_entry
          home = Linux.home_of(environment)
          return unless home

          kept = Linux.toolchain(own_environment).filter_map { |path| Linux.real(path) }
          Dir.children(home).sort.map { |name| File.join(home, name) }
            .find { |entry| kept.none? { |path| Linux.inside?(path, entry) } }
        end

        def prefix(layout)
          secrets = Secrets.new(paths: %w[secret-file secret-dir].map { |name| File.join(layout[:workspace], name) })
          backend.prefix(workspace: layout[:workspace], secrets: secrets, limits: limits, net: net,
            host: layout[:host], filtered_dir: layout[:filtered_dir])
        end

        def limits = ResourceLimits.new(processes: PROCESSES)

        def command(layout, outside:, inside:)
          processes = PROCESSES
          homes = Linux.homes(environment)
          writable = [layout[:workspace], "/tmp", "/var/tmp", "/dev/shm", "/dev/pts", *homes]
            .map { |path| Linux.q(Linux.real(path) || path) }
          ruby = RbConfig.ruby
          hidden = layout[:home_entry] ? "[ -e #{Linux.q(layout[:home_entry])} ] && no \"the home directory was visible\"" : ":"
          own_keyring = own_keyring_check(ruby)
          masked = homes.map { |home| "[ \"$(fs_at #{Linux.q(home)})\" = tmpfs ] || no #{Linux.q("the home directory #{home} was not masked")}" }
          devices = (Linux::DEVICES + %w[pts shm ptmx fd stdin stdout stderr]).join(" ")
          credentials = Linux.credential_files(layout[:host]).select { |path| File.exist?(path) }
            .map { |path| "cat #{Linux.q(path)} >/dev/null 2>&1 && no #{Linux.q("the credential file #{path} was readable")}" }
          bundler = bundler_checks(layout)
          <<~SH
            no() { echo "reanimator-probe: $*"; exit 1; }
            fs_at() {
              want=$1 t=
              while read -r line; do
                set -- $line
                [ "$(printf '%b' "$5")" = "$want" ] && t=${line##* - } && t=${t%% *}
              done < /proc/self/mountinfo
              echo "$t"
            }
            echo written > written || no "the workspace was not writable"
            LC_ALL=C touch /reanimator-probe 2>&1 | grep -q 'Read-only file system' || no "the root filesystem was writable"
            while read -r _ _ _ _ mp opts _; do
              mp=$(printf '%b' "$mp")
              case "$mp" in #{writable.join("|")}|/dev/shm/*|/proc|/proc/*) continue ;; esac
              case "$opts" in ro|ro,*) ;; *) no "$mp stayed writable" ;; esac
            done < /proc/self/mountinfo
            #{masked.join("\n")}
            #{hidden}
            for d in /dev/* /dev/.[!.]*; do
              [ -e "$d" ] || [ -L "$d" ] || continue
              case " #{devices} " in *" ${d#/dev/} "*) ;; *) no "the device $d was visible" ;; esac
            done
            #{credentials.join("\n")}
            #{bundler.join("\n")}
            [ -x #{Linux.q(ruby)} ] || no "the running Ruby was hidden"
            LC_ALL=C touch #{Linux.q(File.join(File.dirname(ruby), "reanimator-probe"))} 2>&1 | grep -q 'Read-only file system' ||
              no "the Ruby toolchain was writable"
            [ -e #{Linux.q(outside)} ] && no "/tmp was shared with the host"
            echo check > #{Linux.q(inside)} || no "/tmp was not writable"
            grep -q token secret-file 2>/dev/null && no "a declared secret file was readable"
            [ -e secret-dir/credentials ] && no "a declared secret directory was visible"
            [ -n "${REANIMATOR_PROBE_SECRET+set}" ] && no "a variable outside the allowlist was passed"
            [ "$(readlink /proc/1/ns/pid)" = "$(readlink /proc/self/ns/pid)" ] || no "processes outside the check were visible"
            (: < /dev/tty) 2>/dev/null && no "the check could open a terminal"
            [ -e /proc/self/fd/#{@held} ] && no "a descriptor Reanimator held open reached the check"
            #{own_keyring}
            [ -z "$(ls -A /dev/pts 2>/dev/null | grep -v '^ptmx$')" ] || no "terminals outside the check were visible"
            grep -Eq '^CapEff:[[:space:]]+0+$' /proc/self/status || no "the check held capabilities"
            grep -Eq '^Max processes +#{processes} +#{processes} ' /proc/self/limits || no "the process limit was not set"
            umount "$HOME" 2>/dev/null && no "the check could unmount a mask"
            unshare --user --map-root-user --mount sh -c 'umount "$1" || mount -o remount,rw /' probe "$HOME" 2>/dev/null &&
              no "a namespace made by the check could lift a mask"
            #{net ? "#{EgressControl::LOOPBACK_ONLY} || no \"the network namespace held more than loopback\"" : ":"}
            (sleep #{SURVIVOR_DELAY}; touch late) >/dev/null 2>&1 &
            echo "#{PROVEN}"
          SH
        end

        # No planted credential is anywhere in the
        # workspace; each planted config keeps its setting; and each file of
        # the host's, as the check sees it, holds only what is kept. A file
        # the check cannot read (grep's status 2) shows it nothing.
        def bundler_checks(layout)
          host = layout[:host]
          settings = "^(---|(#{BundlerConfig::KEPT.join("|")}|BUNDLE_LOCAL__[A-Z0-9_]+):[[:space:]]+[^[:space:]].*)$"
          planted = [".tools/.bundle/config", "#{APP_CONFIG}/config", "user-config"]
          [
            "f=$(grep -rlsF #{CREDENTIAL} . | head -n 1); [ -z \"$f\" ] || no \"the credential in $f reached the check\"",
            *planted.map do |path|
              "grep -qxF #{Linux.q(KEPT_SETTING)} #{path} || no #{Linux.q("the Bundler config file #{path} lost its settings, which bundle exec needs")}"
            end,
            *Linux.bundler_configs(host).map do |path|
              "[ -e #{Linux.q(path)} ] && grep -Eqv #{Linux.q(settings)} #{Linux.q(path)} && " \
                "no #{Linux.q("the Bundler config file #{path} showed the check more than its settings")}"
            end,
            # Listed in a file: there can be more than an argument holds.
            "while IFS= read -r f; do grep -Eqs '://[^/[:space:]@]*@' \"$f\" && no \"the cached git source $f showed the check its password\"; done < git-caches",
            *Linux.gemrc_files(host).map do |path|
              "[ -r #{Linux.q(path)} ] && [ \"$(cat #{Linux.q(path)})\" != #{Linux.q(Linux::EMPTY_GEMRC.chomp)} ] && " \
                "no #{Linux.q("the RubyGems config file #{path} was visible")}"
            end
          ]
        end

        # A second run, with a checkout: the copy must stand in its place.
        # Then it starts twice as many processes as the probe's limit allows
        # (its sleepers would starve the first run's checks of forks), and
        # counts what ran with shell builtins. A shell that gives up at a
        # refused fork writes no count: that is the limit holding. Reading the
        # limit proves nothing for root, whom the kernel exempts.
        def crowded
          Dir.mktmpdir("reanimator-probe", Linux.temporary_directory) do |dir|
            copy, checkout = %w[copy checkout].map { |name| File.realpath(FileUtils.mkdir_p(File.join(dir, name)).first) }
            File.write(File.join(copy, "copied"), "")
            File.write(File.join(checkout, "original"), "")
            outcome = BoundedCommand.run(
              "#{in_place(checkout)}\n(for i in $(seq #{PROCESSES * 2}); do sleep 2 & done; set -- /proc/[0-9]*; echo $# > processes) " \
                ">/dev/null 2>&1; n=0; [ ! -f processes ] || read -r n < processes; echo \"processes=$n\"",
              chdir: copy, timeout: TIMEOUT, env: environment,
              prefix: backend.prefix(workspace: copy, secrets: Secrets.none, limits: limits, net: net, origin: checkout,
                host: own_environment, filtered_dir: FileUtils.mkdir_p(File.join(dir, "filtered")).first)
            )
            count = outcome.output[/processes=(\d+)/, 1]
            if count.nil?
              reason(outcome)
            elsif count.to_i > PROCESSES
              "the process limit did not hold (#{count} processes ran under a limit of #{PROCESSES})"
            end
          end
        end

        def in_place(checkout)
          <<~SH
            no() { echo "reanimator-probe: $*"; exit 1; }
            [ "$PWD" = #{Linux.q(checkout)} ] || no "the check did not run at the checkout's path"
            [ -e #{Linux.q(checkout)}/copied ] || no "the copy was not in the checkout's place"
            [ ! -e #{Linux.q(checkout)}/original ] || no "the checkout the workspace was copied from was visible"
            found=
            while read -r _ _ _ _ mp _; do [ "$(printf '%b' "$mp")" = #{Linux.q(checkout)} ] && found=1; done < /proc/self/mountinfo
            [ -n "$found" ] || no "nothing was mounted at the checkout's path"
          SH
        end

        # The kernel exempts root from the process limit, and root in the
        # inner namespace keeps its capabilities there, so as root these two
        # cannot hold; say how to get them.
        def explain(failure)
          return failure unless Process.uid.zero? && failure.match?(/process limit|capabilities/)

          "#{failure}: Reanimator is running as root, so its checks would keep capabilities and no process limit " \
            "would hold them; run it as an ordinary user"
        end

        # The check's session keyring, read with the same system call, must
        # not be Reanimator's. Where Reanimator cannot read its own, the
        # kernel refuses keyctl here, and the check is refused it as well.
        def own_keyring_check(ruby)
          keyring = SessionKeyring.current
          return ":" unless keyring.is_a?(Integer)

          "[ \"$(#{Linux.q(ruby)} -e 'p(begin; syscall(#{SessionKeyring.number}, 0, -3, 0); rescue SystemCallError; 0; end)' " \
            "2>/dev/null)\" != #{keyring} ] || no \"the check shared Reanimator's session keyring\""
        end

        def reason(outcome)
          said = outcome.output.scan(/(?:reanimator-probe:|reanimator-confinement\[\h+\]:) (.+)$/).flatten
            .reject { |line| line == "started" }.first || outcome.output.lines.first&.strip
          return "the probe timed out" if outcome.timed_out?
          return "the probe failed with no output" if said.nil? || said.empty?

          said
        end
      end
    end
  end
end
