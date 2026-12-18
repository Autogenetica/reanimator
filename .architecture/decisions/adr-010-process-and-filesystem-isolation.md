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
   `balanced` it is **best effort**: applied wherever the host can prove it,
   and where it cannot, checks run unconfined and the `Mode:` line says so.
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
     `~/.config/gem/credentials`, `~/.bundle/config`, `~/.netrc` and
     `$GEM_HOME/credentials`. Review found `BUNDLE_PATH=~/.bundle` exposing
     `~/.bundle/config` and `GEM_HOME=~/.gem` exposing `~/.gem/credentials`.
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
   either way.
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
      the line, or change any result. Text from a check or a contract that reaches a report has its
    control characters removed (`Printable`).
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

- `--mount type=bind` of the disposable copy at its own path: the only host
  path shared. No home, no credential file, no socket; the probe proves the
  workspace is the VM's only virtiofs (or 9p, or FUSE) mount.
- `--read-only` root; tmpfs `/tmp`, `/var/tmp` and `/home/reanimator`
  (`HOME`), each sized to `memory_mb`.
- `--masked-path` over each declared secret inside the copy.
- `--uid`/`--gid` of the invoking user, `--cap-drop ALL`, no `-t`, no
  `--ssh`, `--interactive` only to hand over the started line.
- `--network none --no-dns` when egress is denied.
- `--memory memory_mb`, `--cpus 4`, `--ulimit cpu`, `nofile` and `nproc`.
- `--entrypoint /bin/sh` running a waiter, then the check.

How it is decided, run and ended:

1. **Preconditions, then a probe run.** Apple silicon (`hw.optional.arm64`,
   so a Ruby under Rosetta does not mislead it), macOS 26 or later,
   `container` on PATH at 1.8.0 or later (the release it was proven with,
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
   - no disk device is readable or writable, and no device but `null`,
     `zero`, `full`, `random`, `urandom`, `tty`, `ptmx` is writable;
   - the CPU, open-file and process limits are set, the process limit
     holds (twice as many processes started as it allows, and counted), and
     the container's `memory.max` is `memory_mb`;
   - with denied egress, only `lo` exists and no DNS server is set;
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
     own `Env` (its `PATH`, `GEM_HOME`, `LANG`, ...) applies. Values are
     passed as `--env KEY=value`, never a bare `KEY`, which would copy the
     CLI's.
6. **Ending.**
   - `--rm` removes a container whose check ended.
   - After every run, however it ended, Reanimator runs `container kill`,
     `container delete --force` and then `container inspect` to confirm the
     container is gone, with Ctrl-C and SIGTERM held off until it has. A
     container that is still there makes the check an `error`, even one
     that passed: what it left could still change its workspace.
   - The `container` CLI ending does not stop a container (measured: SIGKILL
     or SIGTERM of the CLI left it running), so killing the process group is
     not enough on its own.
   - macOS has no parent-death signal. A host watchdog started beside the
     CLI checks once a second whether Reanimator is still its parent, and if
     not kills and deletes the container. Measured on this Mac: gone about 0.3
     s after Ctrl-C or SIGTERM, and 0.5 s after SIGKILL of Reanimator, with
     nothing written by the check after. A check can run for up to about
     2 s after a SIGKILL. The disposable copy stays in `$TMPDIR`, as on
     Linux, since no code of Reanimator's runs.
7. **Limits.**
   - Memory and processes bound the whole check: the VM's memory and the
     container's `memory.max` are `memory_mb`, and the tmpfs scratch
     directories count against it; `nproc` counts only the check's own
     processes in its VM. Running out of memory is read from the cgroup's
     `oom_kill` count, which the waiter reports.
   - CPU time and open files are per process (`--ulimit`), CPU with the same
     5 s grace before SIGKILL.
   - 4 CPUs.
   - Address space is not limited: the VM's memory is the stronger bound.
   - Disk written into the workspace is not limited.
   - The check's rlimits are not applied to `container` on the host, which
     they could only stop from starting the VM.
   - Extreme contract values fail closed. Measured: `memory_mb: 1` is
     refused by `container` (minimum 200 MiB), so the check never starts;
     `open_files: 1` stops the VM's setup; `processes: 1` is the process
     limit met. Each is an `error`, never a pass.
8. **Only checks that need no gem install run confined** (decision 7 is a
   later slice).
   - A check whose command runs through the bundle (`bundle`, `rake`,
     `rspec`, `rubocop`, `standardrb`, a `bin/` binstub) in a repository with
     a Gemfile is not run confined. Under `strict` and `local`, or with
     declared secrets, it is not run at all: an `error` that says why. Under
     `balanced` and `custom` it runs unconfined, as any check does where
     confinement is unproven, and the `Mode:` line names it and what an
     unconfined check can do.
   - A confined check that failed saying it could not load what it needs
     (`Bundler::GemNotFound`, `cannot load such file`, ...) is an `error`,
     not a failure. Only failed checks are read so, as for limits.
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
11. **The workspace** is mounted at the path Reanimator gave it, so paths in
    output match. One holding a comma, which `--mount` would read as an
    option, is refused.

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
  refused outright under every posture. Decision 1 makes `balanced`
  best effort; such a check under `balanced` is treated as one on a host
  without confinement and says so. This keeps this repository Alive on a
  Mac, where its suite runs through `bundle exec`.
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
  root-only; `/dev/kmsg` (the VM's own kernel log) is readable. Network: `lo`
  only, or the container network under `balanced`. Environment: the image's
  and the passed names. Descriptors: 0 (`/dev/null`), 1 and 2.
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
  refuses or, under `balanced`, says it ran unconfined.
- **`sandbox-exec` on macOS.** Deprecated, and tested to fail the property
  the submit rung depends on: a background process outlived the check.
- **bubblewrap (`bwrap`).** Does exactly this, well, but is another binary to
  install; the namespaces it uses are reachable directly with `unshare`, which
  egress control already depends on. Worth reconsidering if the hand-built
  mount sequence grows.
- **Separate CI jobs only.** Moving `submit` to a separate job (separate VM)
  protects the token in CI, and the PR #14 design should still document it,
  but it does not protect a developer's machine or the original checkout.
