# ADR-010: Confine executed checks to their workspace

- Status: Accepted (owner's decisions 2026-12-17). Linux built (see "Built:
  the Linux slice") and macOS through Apple `container` (see "Built: the
  macOS slice"); the prepare step (decision 7) and the submit rung (decision
  5) not yet
- Date: 2026-10-30, decided 2026-12-17

## Context

Specification section 12 asks for user, filesystem and resource isolation of
executed checks. Only network egress is built (ADR-007). Today an executed
check runs as the invoking user, can read anything that user can, can write
outside its disposable copy, and can leave processes running after
`BoundedCommand` returns (the process group is killed only on timeout).

That gap is why the submit rung is paused. PR #14 split submission into
`repair --propose` and `submit` so the GitHub token never shares a process with
repository code. Two adversarial reviews showed that is not a boundary while
checks run unconfined: a check started a background process that outlived
`repair --propose`, then rewrote the proposal file and read a later process's
token from `/proc/<pid>/environ`. Every boundary Reanimator wants - the token,
the proposal, the original checkout - depends on the check being unable to
reach it.

## Evidence

On Linux, an unprivileged user can already confine a command this way, with
the same `unshare` that ADR-007 uses for the network. In a stock `ruby:3.3`
container, as an ordinary user, with unprivileged user namespaces allowed
(as on GitHub-hosted runners after the `sysctl` ADR-007 documents):

```
unshare --user --map-root-user --mount --net sh -c '
  mount --bind "$WS" "$WS"            # keep the workspace writable
  mount -o remount,bind,ro /          # everything else read-only
  mount -t tmpfs tmpfs /tmp           # private scratch space
  ...'
```

- A write into the workspace succeeded.
- A write to `$HOME` failed with "Read-only file system", and nothing appeared
  outside afterwards.
- `/tmp` was private: a file written there did not exist outside.
- Reads were *not* confined: a file in `$HOME` was still readable. Masking has
  to be explicit.

`--map-root-user` is required: with `--map-current-user` the mounts are
refused. The process is root only inside its own namespace.

Leftover processes, the second half of the PR #14 attack, end with a PID
namespace. A command that started `(sleep 30 &)` and exited left the `sleep`
running without one; under `unshare --user --map-root-user --pid --fork
--kill-child` it was gone as soon as the command ended, because the kernel
kills every process in a PID namespace when its first process exits. No
`/proc` remount is needed for that.

## Design

`BoundedCommand` gains a confinement prefix alongside the egress prefix, built
the same way: probed once, trusted only after the probe proves the property,
and refused - never silently skipped - where it cannot be had.

1. **Filesystem.** A new mount namespace with the root re-mounted read-only;
   the disposable workspace bind-mounted read-write; a private tmpfs on
   `/tmp`, `/var/tmp` and `/dev/shm`; and tmpfs masks over `$HOME` (with
   bundler and gem caches bind-mounted read-only so `bundle exec` works) and
   any path the contract or configuration names as secret.
2. **Processes.** A PID namespace (`--pid --fork --kill-child`), so when the
   command ends every process it started ends with it - no daemon survives to
   reach a later step. Shown above; no `/proc` remount required.
3. **Resources.** `setrlimit` on CPU time, address space, open files and
   process count, from configuration with conservative defaults. Portable,
   and useful on macOS too.
4. **Proof.** The probe checks each property - a write outside the workspace
   fails, `$HOME` is empty, a background process does not outlive the command -
   the way ADR-007's probe checks for loopback only.
5. **Refusal.** Where confinement is required and cannot be proven (Linux
   without unprivileged user namespaces; a Mac without a proven Apple
   `container`, see decision 2), execution is refused with the reason,
   exactly as ADR-007 refuses unenforceable egress.

With this in place the submit rung can resume from PR #14: `repair --propose`
runs confined, so nothing it executes can outlive it, rewrite the proposal, or
read the submit step's token.

## Decisions (owner, 2026-12-17)

1. **Postures.** Confinement is **required** under `strict` and `local`: where
   it cannot be proven, execution is refused, as for egress. Under
   `balanced` it was **best effort**: applied wherever the host can prove it,
   and where it cannot, checks ran unconfined and the `Mode:` line said so.
   **Amended (owner, 2026-12-21, built 2026-12-23):** `balanced` and `custom`
   refuse too, unless the user passes `--allow-unconfined` for that run.
   - **Why.** A line in the report is read after the code has run. On
     2026-12-18 a reviewer's fork bomb ran on the owner's Mac that way
     (`.architecture/review/SAFETY.md`). It also made whatever breaks the
     proof an escape, and the review of #36 found a repository able to break
     it in four rounds; now that stops the run instead.
   - **Only the user gives it, for one run.** Not the contract, which is the
     repository's, nor an environment variable, which its `.envrc` may set
     (one that sets `RUBYLIB` runs code before Reanimator does, which nothing
     here can stop), nor a committed file name. The permission goes *before*
     the command, `reanimator --allow-unconfined baseline`, and is refused
     after it. Whatever a glob or a script puts on a command line from file
     names comes after the command the user typed, so none can stand there.
     It was an option of each command first, and four review rounds made it
     out of a committed name: one named so, one with it on a second line,
     one split on its spaces by `ls | xargs`, one whose quotes `xargs`
     removed. Each check of the word missed the next form of it.
   - **The rest of the command line is settled before Thor sees it**
     (`CommandLine`), since names could still stand for `--execute`, and
     Thor reads an option on any line of a word and takes a directory named
     `T` for the value of the one before. An option starts with a dash, is
     one the command has, and is no name in the current directory; it is
     given with its value; every other word goes after `--`. A script that
     splits or unquotes names can still ask for `--execute` this way, which
     runs only what can be confined.
   - **One rule for every command that runs a check,** `commission` included,
     though its fixture is Reanimator's own: a connected agent's patch runs in
     it.
   - **Cost.** Until macOS confinement is built, executing anything on a Mac
     needs the flag.
   - **Prior art.** basecamp/hotcell raises `CellNotConfigured` rather than
     fall back to running in the application.
   - **Rejected: asking on a terminal.** CI has none, and a prompt seen on
     every run is answered without being read.
   Where the text below says that `balanced` runs unconfined, it does so only
   with that permission.
2. **macOS: Apple `container`, built together with Linux.** On Apple silicon
   with macOS 26 or later, each check runs in Apple's `container` (one
   lightweight Linux VM per container, Apache-2.0). Only the disposable copy
   is shared, with a read-only root, private `/tmp`, `--network none`, CPU and
   memory caps, and nothing outliving the VM. Reanimator never installs it,
   starts its services or pulls images: it probes a pinned minimum version, a
   running service and a present, pinned image, then proves the properties
   with a probe run, and refuses otherwise. This also lets `strict` and
   `local` execute on a Mac for the first time. Accepted trade-offs: checks
   run on Linux arm64, not macOS, and the report must say so; macOS CI mostly
   refuses (no nested virtualisation), so Linux `unshare` stays the CI path;
   about 0.5-1 s and 1 GiB per check, to be measured. `sandbox-exec` is not a
   confinement mode: tested on macOS 27, a background process outlived it and
   `~/.local/share/gem/credentials` was readable inside. Research, with
   sources: `.architecture/research/2026-12-17-macos-sandbox.md`.
3. **Secrets.** A safe default plus a contract key. By default `$HOME` is
   hidden (Linux: masked; macOS: never shared), with read-only Ruby, Bundler
   and gem caches where checks need them, and only an allowlist of
   environment variables is passed (PATH, LANG, HOME, CI and the like). A
   contract key, `security: { secrets: { paths: [...], env: [...] } }`, can
   add more to hide and can never unhide the defaults.
4. **Resources.** Generous defaults per check: 30 minutes of CPU, 4 GiB of
   memory, 512 processes, 1024 open files. Configurable in the contract, and
   capped by the safety floor. Hitting a limit is an **error** (Unproven, "we
   could not tell"), not a failure of the code, with a message naming the
   limit and the key that raises it.
5. **Submit rung.** Resumes under any posture, but `submit` refuses unless the
   `repair --propose` run that produced the proposal was **proven** confined,
   on Linux or macOS. Best-effort confinement under `balanced` is not enough
   for submission: no proof, no pull request.

6. **Toolchain image (macOS).** The official `ruby` image whose major.minor
   matches the contract's Ruby floor, pinned by digest in Reanimator's own
   source and bumped deliberately. The person running Reanimator pulls it;
   Reanimator only checks it is present. A contract cannot name another
   image in v1, since that would let a repository choose the environment its
   own checks are graded in.
7. **Installing gems.** A separate prepare step runs `bundle install` under
   the same confinement (filesystem, processes, secrets, limits) with network
   allowed only to the gem sources in the lockfile, enforced where the host
   can. The checks themselves still run with the network denied. Under
   `strict` and `local` this is the one network-enabled step, and the report
   names it. The prepare step runs repository code (gemspecs, extension
   builds), which is why it is confined like a check.

## Built: the Linux slice

`Confinement` decides, as `EgressControl` does: a backend is probed once per
process (and network setting), trusted only after the probe proves every
property, and where confinement is required and unproven the run is refused
with the reason - criteria `skipped`, `Mode: not executed - ...`. Every
executed command goes through one `ExecutionBoundary`, which holds the egress
decision, the confinement decision, the environment allowlist and the limits,
so a baseline and a family gate cannot differ.

`Confinement::Linux` runs `unshare --user --map-root-user --mount --pid --ipc
--fork --kill-child` (plus `--net` when egress is denied, so one prefix does
both) around a setup script that, as root of that namespace:

- mounts a fresh `/proc`;
- stages the workspace and the toolchain directories under `$HOME`;
- makes one scratch tmpfs, sized by `memory_mb`;
- re-mounts every mount read-only, repeating the flags the kernel locks;
- mounts a terminal namespace (devpts) of its own;
- replaces `/tmp`, `/var/tmp`, `/dev/shm` and `$HOME` with directories of
  the scratch tmpfs;
- masks `/run/user/<uid>` (read-only) and the common system sockets;
- moves the workspace back read-write and the toolchain read-only;
- puts the workspace in the place of the checkout it was copied from;
- replaces each Bundler and RubyGems file it can locate that may hold a
  credential with a read-only copy without it;
- masks known credential files and each declared secret;
- then `exec`s `prlimit --nproc` and an inner `unshare --user --mount
  --map-user=<uid> --map-group=<gid>` that runs the check.

`BoundedCommand` starts every command, confined or not, in a new session,
in a new session keyring, with `/dev/null` as its input and no other
descriptor, and ends whatever it left in its process group once it exits. `Confinement::Linux::Probe` runs the prefix
and proves each property; a check whose setup fails is an `error`, not a
failure.

### Where the build departs from, or adds to, the design above

1. **A second, inner user namespace.** The design ran the check as root of
   the namespace that made the masks. Such a process can simply `umount
   $HOME` or remount `/` read-write. Entering a less privileged namespace
   locks every mount (the kernel refuses to unmount a locked mount or clear a
   locked read-only flag), and the check, mapped to the invoking user's uid,
   holds no capabilities. The probe tests both escapes, from the check and
   from a namespace the check makes, and reads `CapEff`. **As root this
   cannot hold:** the check would be uid 0 with every capability in its
   namespace, and the kernel never holds root to a process limit. The probe
   therefore fails as root and says so: `strict` and `local` refuse, and
   `balanced` runs unconfined. Run Reanimator as an ordinary user. (Mapping
   root to an unprivileged uid would need the workspace and toolchain
   re-owned; not built.)
2. **A fresh `/proc`.** The design kept the host's `/proc`, which is enough
   to end every process with the check, but leaves `/proc/<pid>/environ` of
   the user's other processes readable - including Reanimator's own, which
   holds every variable the allowlist drops. The check now sees only its own
   PID namespace. Docker masks parts of a container's `/proc`, and the kernel
   then refuses a new procfs, so `bin/ci` adds `--security-opt
   systempaths=unconfined` to its throwaway containers. Hosted runners need
   only the `sysctl` ADR-007 documents, which the stewardship job now runs
   too.
3. **No terminal.** A check that kept Reanimator's controlling terminal could
   open `/dev/tty` and push keystrokes (TIOCSTI) for the user's shell to run
   after Reanimator exited - a full escape, found in review of #33.
   `BoundedCommand` now forks, calls `setsid` and execs, for every check,
   confined or not (the bubblewrap `--new-session` fix for CVE-2017-5226);
   input is `/dev/null`. Confined checks also get their own devpts, so no
   other terminal of the user's is there to write to. The probe proves that
   `/dev/tty` cannot be opened and that `/dev/pts` holds nothing else.
4. **More is masked than `$HOME`.**
   - Known credential files are masked again after the toolchain is bound
     back: `~/.gem/credentials`, `~/.local/share/gem/credentials`,
     `~/.config/gem/credentials`, `~/.netrc` and `$GEM_HOME/credentials`.
     Review found `BUNDLE_PATH=~/.bundle` exposing `~/.bundle/config` and
     `GEM_HOME=~/.gem` exposing `~/.gem/credentials`. Bundler's config files
     are filtered rather than masked (21 below), and so are its git caches and
     RubyGems' gemrc files.
   - The runtime directory is masked, and so are the common sockets of
     Docker, containerd, Podman, the D-Bus system bus, systemd and snapd. A
     socket on a read-only mount still accepts connections, and Docker's
     would be root on the host.
   - An IPC namespace keeps SysV and POSIX IPC private.
   - Other filesystem sockets stay reachable, and under `balanced` the
     host's abstract sockets do too (no network namespace there).
5. **Declared secrets make confinement required under every posture** - both
   `secrets.paths` and, after review, `secrets.env`. An unconfined check can
   read Reanimator's own environment (`/proc/<ppid>/environ` on Linux, `ps
   eww` on macOS), so dropping a name from the check's environment hides
   nothing without confinement. The owner kept this rule (review of #33).
   Reanimator does not scrub its own `ENV`: those interfaces read the
   environment block the process was started with, which `ENV.delete` does
   not erase. The unconfined `Mode:` line says the check could read it.
   `custom` is otherwise treated as `balanced` (best effort): it declares no
   egress rule, and confinement only ever takes access away. A declared
   secret that holds the check's own workspace (for example `/data` with
   `TMPDIR=/data/tmp`) stops the check with an `error` naming it, rather than
   being dropped silently.
6. **Limits are per process, and the report says so.**
   - CPU time and open files apply everywhere. Address space applies on
     Linux only (macOS rejects RLIMIT_AS with EINVAL).
   - The process count applies only inside confinement, where the count is
     the check's own. Outside it, RLIMIT_NPROC counts every process the user
     owns (1300 on the Mac this was built on). The probe starts more
     processes than a small limit allows and counts what ran, rather than
     reading the limit.
   - `/tmp`, `/var/tmp`, `/dev/shm` and `$HOME` share one tmpfs of
     `memory_mb`, so together they hold no more than that.
   - Not limited, and named on the `Mode:` line: memory across a check's
     processes (512 processes may each take `memory_mb`) and disk written
     into the workspace. A cgroup could bound both, but unprivileged cgroup
     delegation is not something the probe can rely on; not built.
   - Keys: `security.limits.{cpu_seconds, memory_mb, processes,
     open_files}`. Floor caps: 7200, 16384, 4096, 65536. A value above a cap
     is cut to it with a note.
7. **Which limit a check met is read from how it ended.** That is SIGXCPU
   (the CPU hard limit sits 5 s above the soft one), or its own output
   (`failed to allocate memory`, `Cannot fork`, `Too many open files`). Only
   a check that already failed is read this way, so a misread turns a
   failure into an error - both block - and never anything into a pass.
8. **The environment allowlist applies to every executed check,** confined
   or not. It starts from `Bundler.original_env`, which restores what
   `bundle exec` changed. When Bundler re-execs itself to the lockfile's
   version, `GEM_HOME` comes back as the bundle's directory rather than the
   user's. That directory is harmless, and `$GEM_HOME/credentials` is masked
   either way. `BUNDLE_GEMFILE` is not passed, since it names a file of the
   checkout, and a set one is warned about: without it a check can pass
   having tested another Gemfile (review of 0.4.0).
9. **Drift records what checks are kept from.** The snapshot records
   declared secret paths, secret environment names and changed limits. A
   secret no longer hidden, or a raised limit, is policy drift; a new secret
   or a lowered limit is benign. A snapshot without these fields reads as
   none declared and the default limits, so existing snapshots, this
   repository's included, compare unchanged. A snapshot whose recorded
   secrets or limits are malformed is refused as invalid, not a crash.

10. **Masks are planned from Reanimator's own environment.** `$HOME`, the
    toolchain and the credential files come from the environment Reanimator
    runs with, never from the check's, which a contract may thin out. Review
    found that `security.secrets.env: [HOME, GEM_HOME]` left the home mask
    with no home to cover, while the report said home was hidden. No other
    contract value can weaken a mask: secret paths only add, a secret that
    holds the workspace stops the check, limits are capped, and the probe
    reads no contract at all.
11. **Nothing else of Reanimator's reaches a check.**
    - Every descriptor but input and output is closed (`close_others`).
      Review wrote to a host file and to the user's terminal through
      descriptors inherited from the shell that started Reanimator.
    - The check joins a new, empty session keyring, through the keyctl
      system call so no keyutils binary is needed; review read a session
      key. Where the kernel refuses keyctl altogether (Docker's default
      seccomp), the check is refused it too. Keys in the user keyring stay
      out of reach unless one grants read to its owner. Their names remain
      listed in `/proc/keys`.
    - The probe holds a descriptor open without close-on-exec and proves the
      check cannot see it, and proves the check's session keyring is not
      Reanimator's.
12. **Whether a confined check started is decided by the setup, not the
    check.** The setup makes a nonce per run and hands a line carrying it
    to the shell that waits for the check. It is passed on descriptor 3,
    from a here-document, and the shell prints it and closes the
    descriptor before the check runs. Whether the check started is decided
    by the first copy of the line in the output, which the setup prints
    before the check exists. The nonce therefore only has to stay secret
    until then.
    - It is in no argv or environment the check's `/proc` shows. In review
      round 4 it had been in the waiting shell's argv, readable from
      `/proc/1/cmdline`. A Linux spec reads every `/proc/*/cmdline` and
      `environ` inside the check to prove it is gone, and another proves the
      descriptor is closed.
    - It is not secret afterwards everywhere. Where
      `kernel.yama.ptrace_scope` is 0 (Docker Desktop, Debian's default),
      the check can read the waiting shell's memory, which `unset` does not
      wipe (review round 5).
    - A check that learns it can at most print the line again after the
      first copy. That cannot fake a setup failure, which is the absence of
      the line, or change any result. Text from a check or a contract that
      reaches a report has its control characters removed (`Printable`).
    - **Line breaks are the report's alone** (`Reports::Lines`, review of
      0.4.0). A break in a value could forge a line, the `Mode:` line above
      all. A report joins its lines with a random mark made for the process;
      any other break came from a value and becomes a space. Cleaning field
      by field was rejected: it had been done for claims and names, and a
      check's id was the field it missed. A spec requires every report to
      take part, and no line starts with a value, which could be a line by
      itself. Warnings and machine output cannot stand between the Actions
      markers, so they are written without a command (`ActionsSurface`).
      Wrapping in a narrow terminal is not closed (`SECURITY.md`).
13. **Unconfined checks.** After an unconfined check exits, whatever it left
    in its process group is ended, not only on timeout (review saw a macOS
    check write after Reanimator finished). A process that made a session of
    its own can still outlive it. The `Mode:` line says what an unconfined
    check could do: read your home directory and Reanimator's environment,
    write outside its copy, signal your processes, and leave such a process
    running. As root it says the check ran as root with full capabilities.
14. **Every home is masked, or the check does not run.** `$HOME` and the
    account's home from the password database are both masked when they
    differ, and credential files are taken from both. Review found that with
    `HOME` unset, or naming no directory, nothing was masked while the probe
    passed. When neither names a directory, the setup stops the check, and
    the probe fails.
15. **Only the toolchain is bound back.** These are kept:
    - the Ruby prefix, the gem directories and `BUNDLE_PATH`;
    - `RBENV_ROOT` and `RUBY_ROOT`;
    - the root behind a `shims` PATH entry.

    Other PATH directories under home stay hidden (review read
    `~/bin/deploy-token` through `PATH=$HOME/bin`).
16. **A `/dev` of the check's own** (like bubblewrap's `--dev`): a small
    read-only tmpfs holding `null`, `zero`, `full`, `random`, `urandom` and
    `tty` bound from the host, its own devpts and `ptmx`, `/dev/shm` from
    the scratch space, and the `fd`/`std*` links. Review wrote to a disk-group
    device node through the user's supplementary groups. The probe fails if
    anything else is in `/dev`.
17. **The check is never PID 1.** A shell waits for it, so signals with
    default disposition (SIGXCPU from the CPU limit, a suite signalling
    itself) behave as they do anywhere else.
18. **Stopping Reanimator stops the check.**
    - On any exception in `BoundedCommand` (Ctrl-C, which no longer reaches
      a check in its own session, or SIGTERM) the check's process group is
      ended before the exception goes on.
    - On Linux, the forked child asks for SIGKILL when Reanimator dies
      (prctl PR_SET_PDEATHSIG), so even SIGKILL of Reanimator ends a confined
      check: its first process is `unshare --kill-child`, and its namespace
      dies with it.
    - An unconfined check's own children are not covered by that, and on
      macOS nothing is. The `Mode:` line says an unconfined check can leave
      a process running that outlives a Reanimator killed outright.
    - The probe fails where the kernel cannot be asked (no prctl number for
      the architecture).
19. **A secret confinement itself needs is refused by name.** A declared
    secret that contains `/dev`, `/proc` or a directory holding the setup's
    tools (`sh`, `mount`, `prlimit`, `unshare`, ...), or lies inside `/dev`
    or `/proc`, stops the check, naming both. Before, it failed later with
    a misleading message ("prlimit is not installed" for `/dev/null`).
20. **A timed-out check keeps what it printed.** Output is read as it
    arrives rather than in 16 KiB blocks.

21. **Bundler and RubyGems credentials are left out where Reanimator can
    locate them.** A later review found the token from `bundle config set
    --local github.com x:TOKEN` readable under `strict` in the official
    `ruby` image, while the `Mode:` line said credential files were hidden.
    That image sets `BUNDLE_APP_CONFIG=/usr/local/bundle`, so the "local"
    config lands outside `$HOME`, on the read-only system mount, where no
    mask reached. Without `BUNDLE_APP_CONFIG` it lands in the checkout's
    own `.bundle/config`, which the disposable copy took along. The same
    file holds `path` (`bin/ci` and the stewardship job set `path /bundle`
    there), so masking it whole would break `bundle exec`. A file bound
    over with `/dev/null`, as other masks are, cannot even be opened, which
    stops Bundler with a permission error. Review of #36 then found the
    first fix too narrow: hidden directories (`.tools/`), a relative
    `BUNDLE_APP_CONFIG`, links, Bundler's git cache and RubyGems' own files
    still held tokens, and a NUL byte, a 200 MB file or a few thousand
    configs could crash or stall Reanimator.
    - **Settings kept, credentials dropped, by an allowlist.** Bundler reads
      a credential from any key named after a host or source URL
      (`BUNDLE_GITHUB__COM`, `BUNDLE_HTTPS://...`), and the same files keep
      mirror URLs, so no list of credential names could be complete.
      `BundlerConfig` keeps every setting Bundler itself names: its
      BOOL_KEYS, NUMBER_KEYS, ARRAY_KEYS and STRING_KEYS (`path`, `without`,
      `gemfile`, `version`, `auto_install`, ...). It also keeps a
      `local.<gem>` override, but only when its value names a directory,
      because a host such as `local.example` is spelled the same and its
      value would be a token. It keeps one `KEY: "value"` per line, as
      Bundler writes them, and drops every other line, as
      `CheckEnvironment` passes only named variables. `mirror.*` and
      `build.*` are dropped: a mirror URL may carry a password, and
      `build.<host>` collides with a host credential. A setting Bundler adds
      later is dropped until it is listed. A check that then fails for want
      of it is an honest failure, never a leak. The first list held only
      the settings this repository uses, and review saw a project with a
      local git override fail ("is not yet checked out"). A real one now
      runs confined in a spec.
    - **The copy stands in the checkout's place** (25 below), so the original
      is out of reach whole. Filtering it file by file missed whatever the
      glob missed.
    - **The copy is filtered as it is made** (`Isolation.copy`), for every
      check, confined or not. That covers every `.bundle/config`, in hidden
      directories too (never inside `.git`), and
      `<dir>/<BUNDLE_APP_CONFIG>/config` for a relative
      `BUNDLE_APP_CONFIG`, which Bundler reads against each app root, and
      any other file named `config` that starts as Bundler writes one
      (`BUNDLE_...:`), since a config written under a `BUNDLE_APP_CONFIG`
      Reanimator's environment does not name is otherwise not found. A link
      to one is replaced by the filtered file, since Bundler follows it.
      The config of each git source cached under the copy (a
      `vendor/bundle`) is filtered too. The run logs which files, never
      what was in them. The copy stays writable.
    - **Files located from Reanimator's own environment**, never the
      check's (10 above), are covered by read-only binds of filtered copies:
      - `$BUNDLE_APP_CONFIG/config`, `$GEM_HOME/config` (where the official
        image's `BUNDLE_APP_CONFIG` points, so it is covered with that
        unset too), and the user's file (`~/.bundle/config`
        under every home, or where `BUNDLE_CONFIG`, `BUNDLE_USER_CONFIG` or
        `BUNDLE_USER_HOME` put it). Relative values are read against the
        directory Reanimator runs in.
      - The bare clone Bundler caches for each git source, under
        `GEM_HOME`, the gem path, `BUNDLE_PATH` (from the environment or a
        located config file) and its user cache. Fetched with a credential,
        its `url` holds `user:token@`, readable from the toolchain directory
        or `/usr/local/bundle`. URLs lose their userinfo and `extraheader`
        lines are dropped. A checkout under `bundler/gems` points at the
        cache path, not the remote, so it holds no credential.
      - RubyGems' gemrc files (`/etc/gemrc`, this Ruby's
        `SYSTEM_WIDE_CONFIG_FILE`, `GEMRC`, `~/.gemrc`,
        `$XDG_CONFIG_HOME/gem/gemrc`), whose `:sources:` may carry a
        password. They are shown as `--- {}`, which RubyGems reads without a
        warning. `$XDG_DATA_HOME/gem/credentials` joins the hidden
        credential files.
      - Round 3 added what real installs showed was missed: a path Bundler 4
        writes without quotes, one named only by the checkout's own config
        (searched and filtered, never bound back), `BUNDLE_USER_HOME/cache`,
        every other Ruby under a version manager's root (bound back whole
        for its shims), any git repository in the copy, such as the bare
        clones `cache_all` left in `vendor/cache` before Bundler 2.6, and
        each of these files where the environment names it inside the
        checkout.
      - Round 4 added a relative `path` (what `bundle config set --local path
        ../shared` writes), read from the directory with the Gemfile; a
        `vendor/bundle` that is a link; the target of a linked config; and
        the configs of the repository around the checkout, a monorepo's top
        or a linked worktree's origin. Hiding that whole repository was
        rejected: packages use what stands beside them, such as a shared
        `bin/`.
      - Round 5 followed a linked worktree to its main checkout, even one it
        lies in, and a submodule to its superproject. A `local.<gem>` is
        kept when its directory exists on the host, which tells a check
        whether that one path exists.
      - Round 10 found the same one level down, behind a linked `vendor` and a
        linked directory of projects, and a superproject that a submodule's
        pointer does not name (its own `.git` directory, or a superproject
        that is itself a linked worktree). Any repository around the checkout
        counts now, except a home that is one.
      - Round 8 found that a `.bundle` that is itself a link (a shared
        `linked_dirs` layout), a linked `vendor/cache` and a nested linked
        `vendor/bundle` led the check to unfiltered files. What each link
        that leads out of the checkout leads to is searched.
      - Round 12 committed `.bundle/config -> ../../app/settings`, a link out
        of the checkout and back in. It was dropped as leading out, before
        anything was filtered, and put back as leading in, with the token
        Bundler had written through it. The checkout's own configs are
        followed there now, and the copy of what each really is is filtered.
        A relative `GEM_HOME` was bound back but its credentials looked for
        as written; both are made absolute.
      - Round 13 found the search failing open. A config over the bounds, or
        with a line Bundler reads and Reanimator did not (indented, or with
        `#` in it), counted as naming no install path, and one loop of links
        hid every cached source beside it. Every reading Bundler could make
        of a line is followed now, a config that cannot be searched stops the
        check, and directories are walked, so each entry fails alone.
      - Round 7 added Bundler's plugins, which it caches beside a config, and
        repositories whose name starts with a dot.
    - **Nothing outside the copy is changed while making it.** Round 6 had a
      committed link that dangled in the checkout and resolved in the copy,
      which stands at another depth, delete a directory of the user's as a
      "declared secret", and `bin/config`, linked to a user's program, empty
      it as a git config. This runs on the host, unconfined, on names the
      repository chooses. Links that lead out now go first, are
      put back last and only for a confined check, and every removal or rewrite goes through
      `Isolation.remove` or `replace`, which refuse an entry whose directory
      is not really in the copy. A spec puts each kind of link in each place
      that is changed and compares everything outside before and after.
    - **A declared secret in the checkout is left out of the copy**, not
      masked there as round 4 had it. The checks of a run share the copy, so
      one could move the masked file's directory, leave a decoy at its path,
      and the next would read the real one.
    - **Bounded input, and nothing in the argument list.** A file over
      64 KiB or 1000 lines, or holding a NUL byte, is not read: it is hidden
      whole, or emptied in the copy. Filtered copies are written to a
      directory of Reanimator's own, made per check and removed after it,
      with a manifest of where each goes and of what is hidden. The setup
      binds that directory into its staging area before `/tmp` is replaced,
      and masks from there. Neither a file's text nor the number of files
      passes through the one `sh -c` argument, which the kernel caps at
      128 KiB. Round 7 used that cap: 500 unreadable files committed under a
      `vendor/bundle` that `BUNDLE_PATH` named made the setup too long, the
      proof failed, and `balanced` ran the checks unconfined. Nothing located
      in the checkout is masked at all now, since the copy stands there.
      Round 8 did the same to the *proof*, which knew no checkout: a config
      linked to `/usr/bin/mount`, names with newlines, 1500 gemrc files. The
      proof is now planned from the account's home and what it plants, never
      from the variables a run is planned from, since `balanced` runs
      unconfined where it fails. TMPDIR was one more (round 9): the proof's
      files, and the setup's, are made in `/tmp`. RubyGems' default path was
      another (round 11), read from Reanimator's own process whatever the
      proof was given: the proof takes only this Ruby's own gem directory.
      Files in home were the last (round 12): `~/.gemrc` is often a link into
      a repository of dotfiles, whose own link then chose what was masked.
      The proof masks only what it plants. A run still masks the home's, and
      never a directory or a system program in place of a file. What a repository puts in the way of a
      check's own setup makes that check an error. Every path goes through
      the manifests, whatever bytes it holds, and no system program or
      library is taken for a credential file.
    - **A search, not a wall.** Rounds 8, 9, 10, 12 and 13 of the #36 review
      each found a place or a spelling this missed. What the confinement
      hides by construction (home, the original checkout, a declared secret)
      holds whatever is in it; this holds only as far as the search goes, so
      it is a second line, and `SECURITY.md` says so. Where the search knows
      it cannot tell, the check is stopped. Rejected: masking every install
      directory outside home, since `bundle exec` needs what is in it. The
      same went for the proof, whose failure let `balanced` run unconfined:
      each input a repository could reach was taken from it as it was found.
      Refusing to run unconfined (decision 1, as amended) closes that by
      construction.
    - **What is not covered.** Only these places are filtered. A file
      nothing in Reanimator's environment or the repository names is not
      found, such as another checkout's `.bundle/config` outside
      `$HOME` (`/work/other-repo`). Such a file is no different from any
      other file holding a token: declare it in `security.secrets.paths`.
      The `Mode:` line says "the Bundler and RubyGems credentials Reanimator
      can locate from its environment and the repository left out", not
      "credential files hidden".
    - **Rejected: masking and passing settings as variables.** Moving `path`
      and the rest into allowlisted `BUNDLE_*` variables would change their
      precedence (a variable beats every file), and the environment
      allowlist would have to take values from files. The filtered copy
      keeps Bundler's own reading of its files unchanged.
    - **The probe** plants a token in each place: a `.bundle/config` in a
      hidden directory, a relative `BUNDLE_APP_CONFIG` and a git cache in
      the copy, and a user config, a user git cache and a gemrc that its
      planning environment names. It proves the token reaches the check
      nowhere, each config keeps `path`, and each such file of the host's
      holds only what is kept. A second run, with a checkout, proves the
      copy is in its place: by the copy's file, the absence of the
      original's, and a mount exactly there.
22. **Denied egress says what it does not cover.** The `Mode:` line said
    only "network egress denied", and `SECURITY.md` "leaving only
    loopback", while a confined check could still send to a listener on a
    path-based Unix socket such as `/run/proxy.sock` (review of the
    follow-ups): a socket on the filesystem is reached through a path, not a
    network interface. The denied-egress reason now names that, and
    `SECURITY.md` says it. Masking every socket under `/run` and `/var/run`
    was considered and not built: a check may need one (a test database's
    socket under `/var/run/postgresql`, the system journal's), the masked
    list already covers the sockets that would be root on the host, and a
    socket outside those two directories would stay reachable anyway.
23. **A user namespace a check makes is left open, and named.** A confined
    check can still `unshare --user --map-root-user --mount` and mount a
    tmpfs of any size there, holding host memory beyond its scratch budget
    (review of the follow-ups). Closing it was tried: setting
    `/proc/sys/user/max_user_namespaces` to 1 in the setup's namespace
    before the inner one is made (bubblewrap's `--disable-userns`) makes
    the kernel refuse any further user namespace ("No space left on
    device"). It was not kept, because it ends nesting: confinement inside a
    confined check, which the stewardship job runs (this repository's suite,
    in its own confined check, confines its specs again) and which any check
    using a sandbox of its own (Chromium's, bubblewrap, rootless containers)
    needs. Measured in the official `ruby:3.4` image with `bin/ci`'s flags:
    with the limit set, the probe inside a confined check fails ("unshare
    failed: No space left on device") and the confinement specs run there
    go from 2 pending to 25, so the stewardship job would still pass while
    proving less. This is the same gap as "memory across a
    check's processes" (6 above), which only a cgroup closes, and the
    `Mode:` line and `SECURITY.md` now name it: not limited, "a tmpfs a
    check mounts in a user namespace of its own". The probe still proves
    such a namespace cannot lift a mask.

24. **The tools that confine come from system directories, never `PATH`.**
    The setup and both probes ran `unshare`, `sh`, `mount` and `prlimit` by
    name. With a relative entry in `PATH` (`bin`, `.`, Rails'
    `.git/safe/../../bin`) those resolve against the directory Reanimator
    runs in, so a repository that commits `bin/sh` had it run on the host,
    unconfined, before anything was proven, and could answer for the probe
    (review of #34; reproduced on Linux with `PATH="bin:$PATH"`).
    `SystemTools` looks only in `/usr/bin`, `/bin`, `/usr/sbin`, `/sbin` and
    `/usr/local/bin`, and takes a file only if it and every directory above
    it, links resolved, is owned by root and writable by no one else. A
    missing tool means confinement is not proven, with the reason. The check
    still gets the `PATH` it was given. Rejected: dropping only relative
    entries, since an absolute one under the user's home can hold what the
    repository's own code wrote earlier. A distribution that keeps these
    tools elsewhere (NixOS) is refused rather than searched. Inside a
    confined check the host's root is not mapped and shows as the kernel's
    overflow number, so that number counts as root's there, and only where
    the namespace has no root of its own; without it, a suite that confines
    checks itself, such as this one, could not run confined.
    Round 3 of the #36 review found the first version incomplete: the proofs
    ran `sed`, `cut`, `tr`, `grep` and `ls` from `PATH`, so the repository's
    ran on the host with Reanimator's environment and could answer for them.
    The network proof now uses shell builtins alone, and both proofs get the
    system `PATH` and nothing that loads code (`RUBYOPT`, `RUBYLIB`). `git`,
    which Reanimator runs to read a repository, may live anywhere the user
    installed it, so it is found through `PATH`, but never by a relative
    entry or inside the repository. Round 4 got past that with a committed
    `bin/git -> /usr/bin/env`, whose real path is the system's, with a
    monorepo's top `bin/`, and with `bin/gpg` run by git itself. An entry is
    judged by its name and its real path against the whole work tree, git
    gets the `PATH` that is left, and is told not to check signatures. Round
    5 committed a directory in the shape of a bare repository, whose own
    config names a program as `core.fsmonitor`: git is told to ignore such
    repositories (`safe.bareRepository=explicit`) and to run no fsmonitor.
    Round 10 found the question asked of the wrong thing. What a repository
    could have supplied was worked out from the one directory git was asked
    about, while the user's PATH led into another: `repair` asks about its
    disposable copies, and a portfolio about each of its members, so the
    checkout's `bin/git` ran. It is asked of the run now (`Git.distrust`):
    every repository named to the command, before any is read, the one
    Reanimator was started in, and every one that owns or contains them. The
    rule for what is bound back asks the same. Round 11 named the checkout
    as macOS also does, under `/System/Volumes/Data`: a directory is compared
    by what it is, not only by its name.

25. **A confined check runs in the copy, mounted at the checkout's path.**
    The setup moves the copy over the checkout and starts the check there,
    after every other mask. Unconfined checks run in the copy where it was
    made, with the environment they had, as before this change.
    - **Why.** Rounds 2 to 7 of the #36 review were largely one problem. The
      checkout was hidden and the copy stood elsewhere, so whatever recorded
      the checkout's path named nothing: setup-ruby's `path`, `GEM_HOME`,
      paths through links, a venv's `python3` and scripts, version managers'
      shims, `activate`, an editable install's `.pth`. Each round found
      another. With the copy in place they are all true, and none is
      rewritten.
    - **Links that lead out are put back for a confined check**, as written,
      after everything else is done to the copy. They were left out so that
      a check could not write through them or prove something other than the
      repository. Confined, nothing outside is writable, and on main a
      check already followed them by the checkout's own path, which was
      visible. So they give it no reach it lacked, and leaving them out broke
      a venv and a shared `vendor/bundle`. The run names them. Round 9
      showed the cost: a `coverage` or `tmp` linked to `/tmp` dangled, and a
      suite that makes its own could not. A link stays out when the check
      cannot reach what it leads to. A `log` linked to a directory outside
      is put back and is read-only, where on main the suite made its own;
      nothing tells it from a shared `vendor/bundle`, and it fails plainly.
      Unconfined, all stay out.
    - **The repository chooses no mount.** A toolchain directory under home
      is bound back only if no step of its path, link by link, passes through
      the checkout, or through the repository around it and out again. Round
      7 committed `.direnv/ruby -> ~/.ssh` under a `GEM_HOME` in the
      checkout, and the keys were bound back; a `shims` directory did the
      same on main. Round 9 got them again: RubyGems resolves GEM_HOME, and
      the resolved path, `~/.ssh`, no longer said how it was reached. Paths
      are judged as they were written, and what a rejected one leads to is
      rejected by every name. Round 11 got them through RubyGems once more:
      its default path follows `XDG_DATA_HOME` and `HOME`, and `Gem.path`
      gives that resolved too; and a relative `GEM_HOME` was rejected without
      what it led to. No path RubyGems has resolved is used now. The
      variables and its defaults are read as written and made absolute, and
      one list (`Linux.kept`) decides what is bound back and which links are
      worth putting back.
    - **A repair's patch is graded in the checkout's place too.** It is
      graded in a copy of a copy, and until round 9 the second stood in the
      place of the first, so the checkout was in reach and its links went
      unjudged.
    - **Where the place meets the masks.** Home, `/tmp`, kept toolchain
      directories and everything hidden are mounted first, and the copy last,
      so a checkout under home, under `/tmp`, or that is home itself is
      visible as its copy. A declared secret *around* the checkout is an
      empty directory with only the checkout in it. A checkout that holds the
      workspace or what the setup needs is refused.
    - **Rejected: rewriting what records the path.** Rounds 3 to 6 built it
      (`Relocation`): settings in configs, variables, `#!` lines, the bodies
      of installed scripts. It was never complete, since anything may record
      a path, and it did harm: with a checkout at `/app` it changed
      `#{root}/app/models` in the repository's own code, and its rewriting,
      on the host, is part of how files of the user's came to be changed.
    - **Rejected: binding the toolchain's directories in the checkout back.**
      Round 2 showed a committed config's `path` choosing the mount
      (`~/.ssh`, the checkout's `.git`).

### Not built in this slice

macOS through Apple `container` (decision 2): built since, see "Built: the
macOS slice". The confined gem-install prepare step (decision 7). The submit
rung (decision 5, PR #14) stays paused until this confinement is merged and
has passed review. Cgroup limits on a check's total memory and disk.

## Built: the macOS slice

`Confinement::AppleContainer` is the second backend behind the same policy
(`Confinement::BACKENDS`). Only the backends for the platform Reanimator
runs on are probed, so a Linux refusal never names Apple `container` and a
Mac's never names namespaces. Nothing about the Linux slice changed.

Each check runs in a `container run --rm` of its own, on Linux arm64 in a
lightweight VM, from the official `ruby` image the contract's Ruby floor
selects. The `Mode:` line says the check ran on Linux arm64 inside Apple
container, not on macOS, and names the image by digest.

What `container run` is given:

- `--mount type=bind` of the disposable copy at the checkout's own path (25
  above), mounted after `/tmp`: the only host path shared. Links that lead out
  of the checkout are not put back, since nothing behind them is shared. No home, no credential file, no socket; the probe proves the
  workspace is the VM's only virtiofs (or 9p, or FUSE) mount.
- `--read-only` root; tmpfs `/tmp`, `/var/tmp` and `/home/reanimator`
  (`HOME`), of a half, an eighth and an eighth of `memory_mb`.
- `--masked-path` over each declared secret inside the copy.
- `--uid`/`--gid` of the invoking user, `--cap-drop ALL`, no `-t`, no
  `--ssh`, `--interactive` only to hand over the started line.
- `--network none --no-dns` when egress is denied.
- `--memory memory_mb`, `--cpus 4`, `--ulimit cpu`, `nofile` and `nproc`.
- `--entrypoint /bin/sh` running a waiter, then the check.

How it is decided, run and ended:

1. **Preconditions, then a probe run.** Apple silicon (`hw.optional.arm64`,
   so a Ruby under Rosetta does not mislead it), macOS 26 or later,
   `container` in a root-owned system directory (24 above; never through
   PATH) at 1.8.0 or later (the release it was proven with,
   and past the GHSA-xwgf-4rc5-p4m4 environment leak), its services running
   (`container system status`), and the pinned image present by digest.
   Each failure is refused by name. A missing image is refused with the
   exact `container image pull` command. Reanimator never installs, starts
   or pulls.
2. **The probe runs exactly the production launch** around a throwaway
   workspace holding a declared secret file and directory, beside a file
   that must stay out of sight, with a terminal and a descriptor held open
   on the host. It proves:
   - the check runs on Linux, as the invoking uid, with an empty effective
     and bounding capability set;
   - the workspace is writable and what it writes reaches the host; the
     root is read-only; `/tmp`, `/var/tmp` and home are writable;
   - the workspace is the only shared host path; neither the host's home
     nor the file beside the workspace exists in the VM;
   - the declared secrets are hidden;
   - a planted variable and the host's home path are not in the check's
     environment;
   - no terminal opens and none is listed; the VM's first process and the
     check hold only descriptors 0-2, and the check's input is `/dev/null`;
   - no disk device is readable or writable, and no device directly in
     `/dev` but `null`, `zero`, `full`, `random`, `urandom`, `tty`, `ptmx` is
     writable;
   - the CPU, open-file and process limits are set, the process limit
     holds (twice as many processes started as it allows, and counted), and
     the container's `memory.max` is `memory_mb`;
   - with denied egress, only `lo` exists. The image's own `resolv.conf` may
     still name a server, which nothing can reach: refusing for that made
     `strict` impossible with the pinned images;
   - the copy stands at the checkout's path, and neither the original nor the
     copy's own path is there;
   - the started line is in no command line in the VM;
   - a background process does not outlive its check;
   - a check that times out loses its container and never does what it
     would have done later;
   - a forked stand-in for Reanimator that SIGKILLs itself mid-check
     leaves no container and nothing written.

   About 7 s, once per process, network setting and Ruby floor.
3. **Network.** On a Mac no namespace can deny egress, so `strict` and
   `local` used to refuse. Where egress is refused for that reason and a
   confinement backend that denies the network itself is proven with the
   network denied, that backend's `--network none` is the denial
   (`EgressControl.denied_by`), and the `Mode:` line says so. Under
   `balanced` the VM has the container network: the internet through NAT,
   other containers on it, and services on this Mac that listen on its
   gateway. The `Mode:` line says that too.
4. **Who runs the check.** The invoking user's uid and gid with no
   capabilities, as on Linux. A waiter shell is PID 1 and the check its
   child, so SIGXCPU and a suite's own signals behave normally; it reads
   the started line from the CLI's input, closes that input, prints the
   line and runs the check.
5. **Environment, on both sides.**
   - `container` itself starts with `PATH=/usr/bin:/bin:/usr/sbin:/sbin` and
     nothing else of Reanimator's, so no variable of the user's can reach
     the VM through the CLI, whatever the CLI does with its own environment.
   - The check gets the allowlist (`CheckEnvironment`) less every name that
     holds a host path (`PATH`, `GEM_*`, `RUBY_ROOT`, `BUNDLE_PATH`,
     `SSL_CERT_*`, ...), less what the contract drops, plus
     `HOME=/home/reanimator` unless the contract dropped `HOME`. The image's
     own `Env` (its `PATH`, `GEM_HOME`, ...) applies. The locale is
     `C.UTF-8`, never the host's: the image has no `en_US.UTF-8`, and Ruby
     then read UTF-8 files as US-ASCII, so correct code failed. Values are
     passed as `--env KEY=value`, never a bare `KEY`, which would copy the
     CLI's.
6. **Ending.**
   - `--rm` removes a container whose check ended.
   - After every run, however it ended, Reanimator runs `container kill`,
     `container delete --force` and then `container inspect` to confirm the
     container is gone, with Ctrl-C and SIGTERM held off until it has. A
     container that is still there makes the check an `error`, even one
     that passed: what it left could still change its workspace.
   - Gone means that the service says it has no such container. A service that
     fails to answer has not said so, and that is an error too, as is a VM
     that never started before its time ran out, or was ended from outside
     while its check ran.
   - After such an end nothing more runs in that copy, and the copy is left
     where it is and named: a VM that may still write to it could swap a
     directory for a link while it is removed, and have what that leads to
     removed instead.
   - The `container` CLI ending does not stop a container (measured: SIGKILL
     or SIGTERM of the CLI left it running), so killing the process group is
     not enough on its own.
   - macOS has no parent-death signal. A host watchdog started beside the
     CLI, in a process group of its own so that a timeout's kill spares it,
     checks once a second whether Reanimator still runs, until the container
     is gone, and if not kills and deletes the container. Measured on this Mac: gone about 0.3
     s after Ctrl-C or SIGTERM, and 0.5 s after SIGKILL of Reanimator, with
     nothing written by the check after. A check can run for up to about
     2 s after a SIGKILL. The disposable copy stays in `$TMPDIR`, as on
     Linux, since no code of Reanimator's runs.
7. **Limits.**
   - Memory and processes bound the whole check: the VM's memory and the
     container's `memory.max` are `memory_mb`, and the tmpfs scratch
     directories count against it; `nproc` counts only the check's own
     processes in its VM. Running out of memory is read from the cgroup's
     `oom_kill` count, which the waiter reports. The scratch directories
     together stay below that memory: when each could fill it, a full `/tmp`
     stalled the VM or ended it before anything could say why, and the code
     was blamed. One that is full says "No space left on device", which is
     read as a limit met.
   - CPU time and open files are per process (`--ulimit`), CPU with the same
     5 s grace before SIGKILL.
   - 4 CPUs.
   - Address space is not limited: the VM's memory is the stronger bound.
   - Disk written into the workspace is not limited, nor is the log
     `container` keeps of a check's output, under the user's Library, until
     the container is removed.
   - The check's rlimits are not applied to `container` on the host, which
     they could only stop from starting the VM.
   - Extreme contract values fail closed. Measured: `memory_mb: 1` is
     refused by `container` (minimum 200 MiB), so the check never starts;
     `open_files: 1` stops the VM's setup; `processes: 1` is the process
     limit met. Each is an `error`, never a pass.
8. **Only checks that need no gem install run confined** (decision 7 is a
   later slice).
   - A check whose command runs through the bundle (`bundle`, `rake`,
     `rspec`, `rubocop`, `standardrb`) in a repository with
     a Gemfile is not run confined. It is not run at all: an `error` that says
     why. Under `balanced` and `custom` the user may allow it
     (`--allow-unconfined`, decision 1 as amended); it then runs unconfined,
     and the `Mode:` line names it and what an unconfined check can do.
   - A confined check that failed saying it could not load what it needs
     (`Bundler::GemNotFound`, `cannot load such file`, ...) is an `error`,
     not a failure. Only failed checks are read so, as for limits. So is one
     whose program is not in the image. What it lacked is read from what it printed, a
     list that cannot be whole: three review rounds each found correct code
     that failed only for being elsewhere (a locale, a name for the uid, a
     Ruby pinned to another patch, `node` under `make`). So the rule is of
     every failure, not of a list. **A check that failed in the VM says that
     it was there, which may be why. Where the user allowed an unconfined run
     it runs once more, unconfined and named, and that result stands**, so
     installing `container` never makes a run worse than the flag alone. It
     runs in a copy of its own, never the VM's: what the failed run left there
     could make it pass, and what is built for Linux does not run on a Mac.
     Checks share a copy and build on each other, so those that had passed
     only in the VM run in the Mac's copy first. One that met a limit, its
     time, or a lost VM does not run again: what ran away in a VM is not let
     loose on the host. Memory and processes are read from the VM's cgroup,
     the other limits from what the check printed, which it can keep silent
     about. A hostile check can fail to be run so; the
     user who gave the flag allowed it.
9. **The image** is chosen by `RubyFloor`: the lowest version any declared
   requirement admits, as major.minor, read like the support-matrix floor.
   Pinned in source by the digest of each multi-platform index, read from
   Docker Hub's registry on 2026-12-18: Ruby 3.2, 3.3, 3.4 and 4.0. No floor,
   an unreadable one, or one with no pinned image is a refusal, not a
   default.
10. **Declared secrets.** Nothing of the host but the copy is ever shared,
    so a declared secret elsewhere is hidden by construction. One inside the
    copy is masked with `--masked-path` (marked experimental in `container`
    1.8; the probe proves it). One that holds the copy stops the check, as
    on Linux.
11. **The checkout's path** is where the copy is mounted, so paths in output
    match. One holding a comma, which `--mount` would read as an option, is
    refused, and so is one that would cover what the VM runs on (`/usr/lib`).

### Where the macOS build departs from, or adds to, decisions 2 and 6

- **A floor with no pinned image is refused, rather than given the newest
  image.** Decision 6 says the image matches the floor. With none, any
  choice would be Reanimator's guess about what the repository supports.
- **The image must be present under its digest reference.** One pulled by
  tag, even with the same digest, is not accepted, because `container run`
  given a reference it does not have pulls it. If the image is deleted
  between the probe and a check, that pull fetches exactly the pinned
  digest, so nothing unpinned can arrive; it is still a pull, and the only
  one this slice can cause.
- **Checks that need the bundle are not confined yet**, rather than
  refused whatever the user passes. Such a check is treated as one on a host
  without confinement: with `--allow-unconfined` it runs and says so. This
  repository's own suite, which runs through `bundle exec`, needs that on a
  Mac.
- **The network for `strict` and `local` on a Mac is the VM's**, not a
  namespace's (above).

### What the VM still holds, stated rather than closed

- **The VM boundary itself.** The check can open vsock sockets and reach
  whatever the runtime exposes to the guest over vsock and virtio; that is
  the Virtualization.framework and `container-runtime-linux` attack
  surface, which no flag narrows.
- **Setuid programs in the image** (Debian's `su`, `mount`, `passwd`, ...)
  still run setuid: no-new-privileges cannot be set through `container
  run`. They can give euid 0 but no capability, since the bounding set is
  empty. euid 0 would own the VM's root-only device nodes, among them its
  own root disk, which `--rm` discards.
- **What the VM sees.** Mounts: the image's ext4 root (read-only), its own
  `/proc` and `/sys` (root-owned), cgroup2, a devtmpfs `/dev` of the VM's
  own devices, `/dev/pts`, `/dev/shm` (64 MiB), `/dev/mqueue`, the three
  tmpfs, the workspace, and the masks. Devices: disks and consoles are
  root-only; `/dev/kmsg` (the VM's own kernel log) is readable, and
  `/dev/vfio/vfio` and `/dev/infiniband/rdma_cm` are open to all. Network: `lo`
  only, or the container network under `balanced`. Environment: the image's
  and the passed names. Descriptors: 0 (`/dev/null`), 1 and 2.
- **A user namespace the check makes** holds capabilities of its own, as on
  Linux (23 above): it can mount a tmpfs there, inside the VM's memory. It
  reaches the VM's own kernel and nothing of the host's.
- **No name for the uid.** The image's `/etc/passwd` lacks the user's uid, and
  `container` shares only whole directories, so none can be given: `whoami`
  and `Etc.getpwuid` fail. A check that failed saying so is an error, not a
  failure, and like one that lacks a gem it runs once more, unconfined, where
  the user allowed that. Running as a uid the image names was rejected: the
  copy would not be the check's to write.
- **The host's `container` configuration** (its kernel, init image and
  default properties) is the user's and is trusted, like the Linux kernel.
- **macOS CI mostly refuses**: hosted macOS runners have no nested
  virtualization. Linux namespaces stay the CI path.
- **Cost**: about 0.5-0.7 s of VM start per check, and each check's VM may
  take up to `memory_mb` of the Mac's memory while it runs.

## Alternatives considered

- **Containers (Docker, Podman).** Strong isolation, but a runtime dependency
  for a tool whose default promises to change nothing, and unavailable in many
  CI and developer setups. Rejected for the same reason as in ADR-007. Apple's
  `container` is the exception on macOS because there is no namespace
  alternative there: it is first-party, gives each check its own VM, shares
  no host path by default, and is optional - where it is absent, Reanimator
  refuses, or under `balanced` with `--allow-unconfined` says it ran unconfined.
- **`sandbox-exec` on macOS.** Deprecated, and tested to fail the property
  the submit rung depends on: a background process outlived the check.
- **bubblewrap (`bwrap`).** Does exactly this, well, but is another binary to
  install; the namespaces it uses are reachable directly with `unshare`, which
  egress control already depends on. Worth reconsidering if the hand-built
  mount sequence grows.
- **Separate CI jobs only.** Moving `submit` to a separate job (separate VM)
  protects the token in CI, and the PR #14 design should still document it,
  but it does not protect a developer's machine or the original checkout.
