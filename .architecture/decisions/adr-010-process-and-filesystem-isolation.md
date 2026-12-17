# ADR-010: Confine executed checks to their workspace

- Status: Accepted (owner's decisions 2026-12-17). Linux built (see "Built:
  the Linux slice"); macOS (decision 2), the prepare step (decision 7) and the
  submit rung (decision 5) not yet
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
both) around a setup script that, as root of that namespace: mounts a fresh
`/proc`; stages the workspace and the toolchain directories under `$HOME` on
a scratch tmpfs; re-mounts every mount read-only, repeating the flags the
kernel locks; puts private tmpfs on `/tmp`, `/var/tmp` and `/dev/shm`; masks
`$HOME`, `/run/user/<uid>` (read-only) and Docker's socket; moves the
workspace back read-write and the toolchain read-only; masks each declared
secret path; then `exec`s `prlimit --nproc` and an inner `unshare --user
--mount --map-user=<uid> --map-group=<gid>` that runs the check.
`Confinement::Linux::Probe` runs that prefix in a throwaway layout and proves
each property; a check whose setup fails is an `error`, not a failure.

### Where the build departs from, or adds to, the design above

1. **A second, inner user namespace.** The design ran the check as root of
   the namespace that made the masks. Such a process can simply `umount
   $HOME` or remount `/` read-write. Entering a less privileged namespace
   locks every mount (the kernel refuses to unmount a locked mount or clear a
   locked read-only flag), and the check, mapped to the invoking user's uid,
   holds no capabilities at all. The probe tests both escapes, from the check
   and from a namespace the check makes.
2. **A fresh `/proc`.** The design kept the host's `/proc`, which is enough
   to end every process with the check, but leaves `/proc/<pid>/environ` of
   the user's other processes readable - including Reanimator's own, which
   holds every variable the allowlist drops. The check now sees only its own
   PID namespace. Docker masks parts of a container's `/proc`, and the kernel
   then refuses a new procfs, so `bin/ci` adds `--security-opt
   systempaths=unconfined` to its throwaway containers. Hosted runners need
   only the `sysctl` ADR-007 documents, which the stewardship job now runs
   too.
3. **More than `$HOME` is masked by default:** the runtime directory and
   Docker's socket, because a socket on a read-only mount still accepts
   connections (Docker's would be root on the host); and an IPC namespace
   keeps SysV and POSIX IPC private.
4. **Declared secret paths make confinement required under every posture.**
   Decision 1 makes it best effort under `balanced`; a contract that names a
   path to hide has stated a promise only confinement can keep, so it is
   refused rather than run with the path visible. `custom` is otherwise
   treated as `balanced` (best effort): it declares no egress rule, and
   confinement only ever takes access away.
5. **Limits are applied where the host honours them.** CPU time and open
   files everywhere; address space on Linux only (macOS rejects RLIMIT_AS
   with EINVAL); the process count only inside confinement, where the inner
   namespace's count is the check's own - outside one, RLIMIT_NPROC counts
   every process the user owns (1300 on the Mac this was built on), so 512
   would stop a desktop session from forking. The `Mode:` line names what
   holds. Keys: `security.limits.{cpu_seconds, memory_mb, processes,
   open_files}`; floor caps 7200, 16384, 4096, 65536. A value above a cap is
   cut to it with a note, as the floor clamps autonomy, rather than refused.
6. **Which limit a check met is read from how it ended** - SIGXCPU (the CPU
   hard limit sits 5 s above the soft one so the cause is named), or its own
   output (`failed to allocate memory`, `Cannot fork`, `Too many open
   files`). Only a check that already failed is read this way, so a misread
   turns a failure into an error - both block - and never anything into a
   pass.
7. **The environment allowlist applies to every executed check,** confined
   or not, since it needs no kernel support. It starts from the environment
   Reanimator was started with (`Bundler.original_env`), so `bundle exec
   reanimator` does not hand a check Reanimator's own Gemfile.
8. **Not in drift yet.** Declared secrets and changed limits change the
   contract's fingerprint (`policy_version`), but the drift snapshot does not
   record them, so removing a secret path or raising a limit is not reported
   as policy drift. A follow-up.

### Not built in this slice

macOS through Apple `container` (decision 2) - `Confinement::BACKENDS` is the
seam for it; until then a Mac refuses under `strict` and `local` and runs
`balanced` unconfined. The confined gem-install prepare step (decision 7).
The submit rung (decision 5, PR #14), which should now resume against
`Confinement::Decision#confined?`.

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
