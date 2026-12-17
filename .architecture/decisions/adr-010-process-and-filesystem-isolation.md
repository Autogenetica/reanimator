# ADR-010: Confine executed checks to their workspace (proposed)

- Status: Accepted (owner's decisions 2026-12-17); not yet built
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
