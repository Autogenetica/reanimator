# macOS sandboxing for executed checks: the Apple `container` path for ADR-010

Research date: 2026-12-17. No code changes or commits, and nothing installed, started or pulled.

Legend:
- **[local]**: verified on this Mac.
- **[read]**: read in the cited source.
- **[inferred]**: my reasoning from the design, not stated in a source. Prove it by experiment before relying on it.

## 0. This machine [local]

| Probe | Result |
|---|---|
| `sw_vers` | macOS **27.0.1** (build 26A434), Darwin 27.0.0 |
| `uname -m` / CPU | `arm64`, Apple M5 Max; `kern.hv_support = 1` |
| `which container` | **not installed** (`container not found`). `container --version` and `container system status` could not run. |
| Docker | `/usr/local/bin/docker` points to **OrbStack** (engine 29.8.2, running, Linux 7.2.12-orbstack). `ruby:3.3`, `ruby:3.4`, `ruby:4.0.8` and slim variants are already cached locally. |
| `sandbox-exec` | Present at `/usr/bin/sandbox-exec`. Its man page header reads "execute within a sandbox (**DEPRECATED**)". It still works on macOS 27 (experiment in §4.1). |
| This repo's `Gemfile.lock` | `PLATFORMS arm64-darwin-23, ruby`. It has **no `aarch64-linux`** platform, `BUNDLED WITH 4.0.20`, and the host runs Ruby 4.0.7 (arm64-darwin23). |
| Host secret worth noting | `~/.local/share/gem/credentials` exists (RubyGems API key file). It is exactly what `$HOME` masking must hide. |

## 1. What Apple's container primitive is

- **Two projects, both Apache-2.0** [read: `gh api repos/apple/container`, `repos/apple/containerization`]:
  - **Containerization** (https://github.com/apple/containerization) is a **Swift package**, a library. It manages OCI images, builds ext4 filesystems, ships an optimised Linux kernel config and boots one lightweight VM per container through **Virtualization.framework**. Inside the VM it runs `vminitd`, a small Swift init that serves a gRPC API over vsock. It now also has a Linux backend (cloud-hypervisor + KVM).
  - **container** (https://github.com/apple/container) is the **CLI plus launchd services** built on that package: `container-apiserver` (a launch agent), XPC helpers for images, networks and machines, and one `container-runtime-linux` helper per container (https://github.com/apple/container/blob/main/docs/technical-overview.md).
- **Apple silicon only.** "You need a Mac with Apple silicon to run `container`" (apple/container README).
- **macOS version.**
  - README: "designed to run on **macOS 26 or later** … We do not support older versions of macOS". Release 1.8.0 included "Update macOS version requirement in README".
  - The technical overview still says it *can* run on macOS 15, "but we don't recommend that configuration". On 15, `container network` commands and `--network` "will result in an error", containers cannot reach each other, and a subnet disagreement can leave containers "completely cut off from the network". **Treat macOS 15 as unsupported.**
  - The Containerization *package* requires macOS 26 and Xcode 26 to build [read].
  - Nobody has tested macOS 27 (this machine) with it here.
- **Maturity** [read: `gh release list -R apple/container`]:
  - First release was 0.x in mid-2025 (repo created 2025-05-30). **1.0.0 shipped 2026-06-09**, and releases have come roughly monthly since: 1.1, 1.2.x, 1.3.x, 1.4.1, 1.5, 1.6.x, 1.7.1, then **1.8.0 on 2026-12-15**. The repo has about 52k stars.
  - Compatibility promise: "release versions are product versions, not semantic versions". The CLI "generally preserves backward compatibility within a major release". `cluster` and `--masked-path`/`--read-only-path` are explicitly experimental.
  - 1.0.0 made breaking CLI changes (TOML config replaced `system property`, and the JSON output shape changed). Pin a minimum version and parse output defensively.
  - Security advisories are steady. Most matter only to image or build handling, but one matters here: **GHSA-xwgf-4rc5-p4m4**. Before **1.2.0**, an image's bare-name `Config.Env` entries inherited values from the *launching process's* environment, so a malicious image could pull host secrets into the container. Require **≥ 1.2.0**. 1.8.0 fixed a batch of EXT4 parser advisories, so prefer ≥ 1.8.0. (https://github.com/apple/container/releases/tag/1.8.0, `gh api repos/apple/container/security-advisories`)
- **Known limitations** [read, technical overview]:
  - Freed guest memory is not returned to the host (only partial ballooning).
  - Clients running in App Sandbox are not supported. That is irrelevant for a CLI gem.
  - Install is a signed `.pkg` that needs an **admin password** and writes to `/usr/local`. Then `container system start` must run (README).
  - [recalled, unverified] The first `system start` offers to download a default kernel.

## 2. Fit for running a Ruby project's checks

### Startup latency

- [read] Containerization README: "Containers achieve **sub-second start times**". WWDC25 "Meet Containerization" (https://developer.apple.com/videos/play/wwdc2025/346/): "Within a few hundred milliseconds, we're dropped into an interactive shell."
- [local] **Not measured**, because `container` is not installed.
- [inferred] Expect roughly 0.5–1 s of VM boot per check on top of the check itself. Reanimator runs a handful of checks per baseline, so this is acceptable. One VM per *run*, with `container exec` per check, would amortise the boot but weakens the "nothing outlives the check" property.

### Mount only the disposable workspace

- [read] `container run` takes `-v host:guest` or `--mount type=bind,source=…,target=…[,readonly]` (bind is virtiofs), plus `--tmpfs` and `--mount type=tmpfs,size=…,mode=…` (https://github.com/apple/container/blob/main/docs/volumes.md).
- **Nothing from the host is shared unless named.** Per-container VMs mean "you mount only necessary data into each VM" (technical overview). WWDC: "only the container requesting the directory has access to the contents."
- `$HOME` is therefore not masked but simply **absent**, which is stronger than the Linux design's tmpfs mask. Note that the `home-mount` default of `rw` applies only to `container machine`, not to `container run` (command reference).
- Volumes doc warning: "A read-write bind mount lets the container modify the host files you share." So mount only the disposable copy, never the original checkout.
- [inferred] Ownership: files written as root inside the guest will likely appear on the host owned by the invoking user, through virtiofs. Check this.

### Read-only root

- [read] `--read-only` mounts the root filesystem read-only. `--read-only-path` and `--masked-path` are experimental. Default masked and read-only paths are listed in https://github.com/apple/container/blob/main/docs/runtime-configuration.md.
- Combine `--read-only` with `--tmpfs /tmp` and `--shm-size`.
- Two caveats:
  - Issue #1737: bootstrap fails on images without a writable `/etc`.
  - Issue #2101: socket relay fails on tmpfs with a read-only root.
  - Neither affects plain `ruby:*` images, but the probe must run with exactly the flags used in production.

### Network off or restricted

- [read] **`--network none`** exists (`NetworkClient.noNetworkName = "none"` in source; issue #386 was implemented, and issues #1037 and #2101 use it). Add `--no-dns`.
- `container network create --internal` gives a host-only network (macOS 26+).
- No per-destination allowlist exists. The registry allowlist for `balanced` would still be advisory, exactly as on Linux today.

### CPU and memory limits

- [read] `--cpus` and `--memory` size the VM itself, with defaults of 4 CPUs and 1 GiB. That is a hard ceiling for everything inside the check, which is stronger than per-process rlimits.
- `--ulimit cpu=…,nproc=…,nofile=…,fsize=…` sets Linux rlimits on the init process. Avoid `nofile=unlimited`, which fails (https://github.com/apple/container/blob/main/docs/ulimits.md).
- Overcommit is not rejected (resource-usage.md).
- The wall-clock timeout stays Reanimator's job: `BoundedCommand` kills the CLI, then runs `container stop`/`kill`.

### Nothing outlives the check

- [read] Each container is its own VM. `vminitd` is PID 1 and supervises "all processes running inside the virtual machine" (WWDC). `--rm` "removes the container when it exits" (README).
- [inferred, must be proven by the probe] When the main process exits, the container stops and its VM is torn down, so background children die with it. This is the VM equivalent of the PID namespace's kill-on-exit. It is the property the PR #14 attack needs, so the probe must demonstrate it, not assume it (§3).
- Residual risk: the host-side `container-apiserver` and runtime helpers are long-lived launchd services that the *user* owns. A check cannot reach them from inside the guest (no host mount, no network). Still, anything else running as the user on the host can talk to them over XPC, which is the same trust level as today.

### The Ruby toolchain inside

- [read] Images are OCI images "from any standard container registry" (README), so `ruby:3.4`/`ruby:4.0` from Docker Hub work. They are stored in the local content store (`container-core-images`) and reused across runs.
- `container image pull`, `image ls`, `image inspect`, `save` and `load` exist (command reference), so an image can be loaded offline from a tarball.
- **Gems are the hard part.** The host's installed gems were built for `arm64-darwin`. Pure-Ruby gems would load from a read-only mount. **Native extensions will not.**
- In practice the check needs a Linux-built bundle. The options:
  1. A **two-phase run**. A *prepare* step runs `bundle install` into a named volume or cache dir keyed by Gemfile.lock hash and Ruby image digest, **with registry network**. Then the *check* runs with `--network none` and the bundle mounted read-only.
  2. `vendor/cache` (`bundle cache --all-platforms`) committed or prepared on the host, then `bundle install --local` inside with no network.
  3. A per-repo image built with `container build`. This is heavier and needs the BuildKit builder VM.
- Under `strict`/`local` (network denied), option 1's prepare step is itself a network-using step that runs repository-controlled code: gem install hooks and native extension builds via `extconf.rb`. It must run under the **same VM confinement**, with the network on only for that step. That is an owner decision.

### What breaks because checks run on Linux, not macOS

- **Lockfile platforms.** This repo's lock lists only `arm64-darwin-23` and `ruby` [local].
  - Bundler needs `aarch64-linux` (or the generic `ruby` platform) to resolve. `bundle lock --add-platform` "force[s] bundler to re-resolve and consider the new platform" (local `bundle help lock`).
  - [read, recalled, not verified here] With `BUNDLE_FROZEN`/deployment, Bundler refuses to modify the lockfile. A missing platform then becomes an error, and **that error must not be reported as a check failure of the repository**.
  - Where `ruby` is in PLATFORMS, gems with precompiled platform variants (nokogiri, ffi, google-protobuf, grpc, sqlite3) fall back to source builds. That needs compilers and headers (full `ruby:*` images have them; `-slim` do not) and adds minutes.
- **macOS-only gems and code.** Examples: anything that shells out to `xcrun`, `security`, `launchctl` or `osascript`; gems like `rb-fsevent` or `terminal-notifier`; `RUBY_PLATFORM =~ /darwin/` branches; case-sensitivity differences (APFS is case-insensitive by default, ext4 is not); `/private/tmp` vs `/tmp` path assumptions; `gem build` signing with keychain identities.
- **Semantic consequence.** A green check under the macOS sandbox proves "**this repo's checks pass on Linux arm64**", not "they pass on this Mac".
  - For most Ruby gems that is the *more* relevant claim, because CI runs Linux.
  - But it can disagree with the developer's local `bundle exec rspec`. The report must say which platform ran, and drift or snapshots must not treat platform as invisible.

## 3. How Reanimator could probe it and refuse

The probe follows ADR-007 and ADR-010: probe once, trust nothing unproven, refuse with a reason. Never start services, install or pull implicitly, which keeps the read-only, change-nothing north star.

**Preconditions.** Each is cheap and maps to a precise refusal message:

1. The platform is `arm64-darwin` and the OS is ≥ 26 (`sw_vers -productVersion`). Otherwise refuse: "requires Apple silicon and macOS 26+".
2. `container` is on PATH and `container --version` is ≥ the pinned minimum (≥ 1.2.0 for the env-leak fix; prefer ≥ 1.8.0). Otherwise refuse with an install hint.
3. `container system status` exits 0. Otherwise refuse: "container services are not running; run `container system start`". Reanimator must not start them itself.
4. `container image inspect <pinned ruby image@digest>` succeeds. Otherwise refuse with the exact `container image pull …` the user can run. No silent pull, both because offline would hang and because the image is an unreviewed input. Pin by **digest**, not tag.

**Proof run.** One `container run --rm` with *exactly* the production flags: `--network none --no-dns --read-only --tmpfs /tmp --cpus N --memory M --ulimit …`, `-v <disposable probe dir>:/workspace`, `-w /workspace`, `--env` only for the allowlisted variables, `--entrypoint /bin/sh`. It asserts:

- `uname -s` is `Linux`. This shows it really is the guest and not a host fallback.
- A write to `/workspace/ok` succeeds **and is visible on the host**.
- A write to `/` fails, and so does a write to `/usr`.
- A write to `/tmp/x` succeeds and does not appear anywhere on the host.
- The host's `$HOME` path does not exist inside, or is empty. A host sentinel file in the probe dir's *parent* is not visible.
- `/sys/class/net` lists only `lo`, or nothing, and a TCP connect to a literal IP fails. This mirrors the ADR-007 empty-netns proof.
- **Nothing outlives the check.** The probe starts `(sleep 3; echo alive > /workspace/late) &` and exits at once. The host waits more than 4 s after `container run` returns and asserts `late` never appears and `container ls -a` no longer lists the container. This is the PR #14 property and the one that sandbox-exec fails (§4.1).
- `ulimit -a` matches the requested limits.

**Failure modes and how to classify them.** All of them are *refusals or errors*, never a passed or failed check:

- Not installed or too old: refusal.
- Services stopped, or the apiserver XPC is unreachable: refusal.
- Kernel not installed (first-run state): refusal [recalled].
- Image missing: refusal with the pull command.
- Offline: irrelevant if we never pull.
- **Running inside a VM without nested virtualization.**
  - Example: GitHub-hosted arm64 macOS runners. https://github.com/actions/runner-images/issues/9254 and https://github.com/actions/runner-images/issues/9460 report that they do not support nested virtualization.
  - Nested virtualization needs M3+ and macOS 15+ in the outer guest (secondary sources only).
  - Expect `run` to fail, so the outcome is a refusal. So **macOS CI will usually refuse**, and the Linux `unshare` path stays the CI story.
- vmnet subnet trouble: refusal, with the stderr captured.
- Proof assertion mismatch: refusal naming the property.
- Timeout on boot: an error, not a pass.

## 4. Alternatives, compared on the same axes

| Option | Write confinement | Read/secret masking | Network off | Kills leftovers | Resources | Same OS as dev | Install/maturity | Verdict |
|---|---|---|---|---|---|---|---|---|
| **Apple `container`** | Yes, only named mounts | Yes, host invisible | `--network none` | Yes, VM teardown [inferred] | VM CPU/mem + rlimits | **No (Linux)** | pkg + admin, macOS 26+, 1.x and monthly | **Recommended** |
| **sandbox-exec / Seatbelt** | Yes [local] | Only with an explicit deny-read profile; reads are open by default [local] | Yes [local] | **No** [local] | No; rlimits only via `setrlimit` | **Yes (macOS)** | Built in, ~20 ms [local], **deprecated** | Weaker, documented mode at most |
| **Virtualization.framework directly** | You build it all | Yes | Yes | Yes | Yes | No | Needs a signed Swift helper with the `com.apple.security.virtualization` entitlement [recalled; Apple page not machine-readable here], plus kernel, init and rootfs | Reinvents Containerization. Reject. |
| **Containerization (Swift package)** | Yes | Yes | Yes | Yes | Yes | No | Ship a signed Swift binary inside a Ruby gem, macOS 26 + Xcode 26 to build | Later, only if the CLI becomes a problem |
| **Lima/Colima** | Shared VM; default template mounts **`~` read-only** and VZ is the default on macOS ≥ 13.5 (https://raw.githubusercontent.com/lima-vm/lima/master/templates/default.yaml) | Host home visible by default | Configurable | Only if a container runtime runs inside | VM-level | No | Homebrew, long-lived VM | Weaker default posture, heavier |
| **Docker Desktop / OrbStack** | Container mounts | Yes | `--network none` | Yes, per container | `--cpus/--memory/--pids-limit` | No | Third-party, licensing (Docker Desktop), one shared VM | ADR-010 already rejected "Containers (Docker, Podman)" as a dependency. OrbStack is present here [local] but third-party. |
| **bubblewrap equivalent** | none exists on macOS | — | — | — | — | — | — | No macOS namespaces, so nothing to wrap |
| **ADR-010 `unshare` inside an Apple container** | Redundant | Redundant | Redundant | Redundant | — | No | Needs user namespaces in Apple's minimal kernel config [unknown] | Not needed. The VM is the stronger boundary. Reuse the *probe assertions*, not the mechanism. |

### 4.1 sandbox-exec experiment [local, macOS 27.0.1]

The profile was `(allow default) (deny network*) (deny file-write*) (allow file-write* (subpath WS) (literal "/dev/null"))`.

- A write inside WS succeeded. A write outside failed with "Operation not permitted". `curl https://example.com` failed: "Could not resolve host". Overhead was about 19 ms.
- **`(sleep 20 &)` was still running after `sandbox-exec` returned.** The child keeps the sandbox, so it still cannot write outside WS, but **it can still rewrite files inside the workspace later**. That is exactly the PR #14 shape when the proposal lives there.
- `~/.local/share/gem/credentials` was **readable inside**. Denying reads of `$HOME` needs a deny-default profile, which is hard to get right for Ruby: dyld, Homebrew and rbenv paths, Xcode CLT.
- Sources:
  - Seatbelt cannot be nested. Bazel falls back from darwin-sandbox in that case (https://bazel.build/docs/sandboxing).
  - SBPL is undocumented (https://github.com/bkircher/seatbelt).
  - Anthropic's sandbox-runtime uses it anyway (https://github.com/anthropic-experimental/sandbox-runtime).
  - Note the contradiction: "deprecated", yet it is still shipped and still used by Bazel, Chromium-style tools and agent sandboxes.
- I stopped the leftover `sleep` afterwards.

## 5. Recommendation for ADR-010's macOS path

**Adopt Apple `container` as the macOS confinement backend:**

- Apple silicon and macOS 26+ only, pinned to a minimum version (≥ 1.8.0 suggested).
- Opt-in by being installed, never installed or started by Reanimator.
- Probed and refused exactly like Linux.

Keep "refuse" as the answer everywhere else: Intel, macOS ≤ 15, not installed, services stopped, nested-virt CI. Do **not** offer sandbox-exec as a confinement mode. It fails the "nothing outlives the check" property that the submit rung depends on, and reads stay open. At most, a later ADR could make it an explicitly labelled *defence-in-depth* layer that never satisfies "confined".

**Trade-offs the owner must accept:**

1. **Checks run on Linux arm64, not macOS.** Results can differ from the developer's local run. Lockfiles without a Linux or `ruby` platform cannot install under frozen settings, and macOS-only code paths will not be exercised. The report and contract must name the execution platform.
2. **A toolchain image is a new trusted input.** It needs a pinned digest, a user-run pull and an update story. Which image, and whether a contract may name one, is a decision.
3. **Gem installation needs the network,** and under `strict`/`local` that is a separate, confined, network-enabled prepare step, or it requires `vendor/cache`. This is a policy choice about whether "egress denied" means "for the check" or "for the whole run".
4. **External dependency.** A signed Apple pkg that needs admin to install, launchd services and roughly monthly releases with occasional breaking CLI or JSON changes. ADR-010 rejected Docker and Podman as a dependency. This is the same kind of dependency, justified by being first-party, per-container-VM and having no default host mounts. The ADR must record why that rejection does not apply.
5. **macOS CI will mostly refuse** (no nested virt on hosted arm64 runners). Linux `unshare` remains the CI path. Local developer machines are where this helps.
6. **About 0.5–1 s of VM boot per check**, plus a one-time image pull of hundreds of MB, plus about 1 GiB of RAM per running check by default.

**Smallest viable first slice.** It is read-only, adds no gem plumbing, and its value is that macOS stops being an unconditional refusal:

1. Add a `MacContainerConfinement` probe:
   - Run preconditions 1–4 from §3 and the full proof run against a disposable probe directory, using a **user-supplied, already-pulled** pinned Ruby image.
   - Report `confined: proven` or a precise refusal.
   - This is spec-able with stubbed command output, plus one pending, macOS-26-only example in the style of the existing "1 pending off Linux".
2. Wire it into `BoundedCommand` as the confinement prefix on `arm64-darwin`:
   - `container run --rm --network none --no-dns --read-only --tmpfs /tmp --cpus --memory --ulimit -v <disposable copy>:/workspace -w /workspace <image@digest> <check>`.
   - Pass a clean, allowlisted environment.
   - On timeout, run `container kill` and then `rm`.
3. In this slice, run only checks that need **no gem install**: the repository already has a Linux-resolvable lock *and* `vendor/cache`, or a check like `ruby -c`/`gem build`. Everything else gets a clear "needs a Linux bundle; not yet supported" refusal. The prepare step (trade-off 3) is the second slice, after the owner decides on network-for-install.
4. Before claiming it works, follow the repo's verify-by-running rule:
   - Install `container` (owner's call).
   - Pull `ruby:4.0` by digest.
   - Run `baseline . --execute` on this Mac.
   - Measure per-check latency.
   - Confirm the leftover-process assertion against a fixture whose check does `(sleep 3; touch late) &`.

## Sources

- https://github.com/apple/container: README, docs/technical-overview.md, docs/command-reference.md, docs/volumes.md, docs/networking.md, docs/resource-usage.md, docs/ulimits.md, docs/runtime-configuration.md (read via `gh api` on 2026-12-17)
- https://github.com/apple/container/releases (1.0.0, 1.8.0 notes); issues #386, #1037, #1737, #2101; advisory GHSA-xwgf-4rc5-p4m4
- https://github.com/apple/containerization (README)
- https://developer.apple.com/videos/play/wwdc2025/346/ ("Meet Containerization")
- https://raw.githubusercontent.com/lima-vm/lima/master/templates/default.yaml, https://lima-vm.io/docs/config/mount/
- https://bazel.build/docs/sandboxing, https://github.com/bkircher/seatbelt, https://github.com/anthropic-experimental/sandbox-runtime
- https://github.com/actions/runner-images/issues/9254, https://github.com/actions/runner-images/issues/9460
- Local: `sw_vers`, `uname -m`, `sysctl`, `man sandbox-exec`, `docker info`, `bundle help lock`, this repo's `Gemfile.lock`, sandbox-exec experiment
- ADR-010 draft: `gh pr diff 17` (Autogenetica/reanimator)
