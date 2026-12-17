# Security Policy

Security is part of Reanimator's design, not a hidden settings page. The tool
treats repository content, issues, logs, pull requests, and external
documentation as **untrusted input**, and treats coding-agent responses as
**untrusted proposals** until they are independently evaluated.

## Reporting a vulnerability

Please report suspected vulnerabilities privately to **v@codenamev.com** rather
than opening a public issue. Include a description, reproduction steps, and the
affected version. You will receive an acknowledgement, and a coordinated fix and
disclosure timeline.

## Design guarantees relevant to security

- **Read-only by default.** Inventory, classification, discovery, and baseline
  require no write permission and never modify repository source.
- **Disposable-workspace execution.** When checks execute, they run inside a
  throwaway copy of the repository, never the original working tree, so a build
  or test cannot mutate the real checkout (no stray artifacts).
- **Bounded execution.** Any executed check is opt-in (per run and globally) and
  runs under a hard wall-clock bound that terminates the entire process group,
  so a spawned child cannot outlive the bound.
- **Network egress follows the posture.** Under `strict` and `local`, which deny
  egress, executed checks run inside an empty network namespace (unprivileged
  `unshare` on Linux), leaving only loopback. Where that cannot be enforced — macOS,
  or Linux without unprivileged user namespaces — Reanimator refuses to execute
  and says why, rather than running unprotected. GitHub-hosted Ubuntu 24.04
  runners restrict these namespaces by default; run
  `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0` before
  Reanimator to enforce rather than refuse; the same setting lets checks be
  confined (below). Under `balanced` the network is
  not restricted: its package-registry allowlist is advisory, and every executed
  baseline says so.
- **Executed checks are confined on Linux** (ADR-010). With unprivileged user
  namespaces, each check runs in its own user, mount, PID and IPC namespaces:
  every mount read-only except its disposable copy; a private tmpfs on `/tmp`,
  `/var/tmp` and `/dev/shm`; `$HOME` masked, with only the Ruby, gem and
  Bundler directories under it bound back read-only; the user's runtime
  directory and Docker's socket masked; a fresh `/proc` showing only the
  check's own processes; and every process it started ended when it ends. The
  command runs in a second, inner user namespace as the invoking user's own
  uid with no capabilities, so it cannot unmount a mask or remount anything
  writable. A probe proves each of these on the host, once per process,
  before any check is trusted to it.
- **Confinement follows the posture.** `strict` and `local` require it: where
  it cannot be proven - macOS, or Linux without unprivileged user namespaces -
  Reanimator refuses to execute and says why. `balanced` and `custom` confine
  where it is proven and otherwise run checks unconfined, and the `Mode:` line
  says so: such a check runs as you, can read your home directory and can
  write outside its copy. A contract that declares secret paths
  (`security.secrets.paths`) requires confinement under every posture.
- **Environment allowlist, everywhere.** Executed checks receive only `PATH`,
  `HOME`, `USER`, `LOGNAME`, locale (`LANG`, `LANGUAGE`, `LC_*`), `TERM`, `TZ`,
  `CI`, `NO_COLOR`, `SSL_CERT_FILE`/`SSL_CERT_DIR`, and the Ruby, gem and
  Bundler settings that select a toolchain (`GEM_*`, `RUBY*`, `RBENV_*`, and
  named `BUNDLE_*` settings - never `BUNDLE_<HOST>` credentials). Tokens,
  proxy settings, `SSH_AUTH_SOCK` and `TMPDIR` are not passed. A contract can
  drop more names (`security.secrets.env`) and cannot add one back.
- **Resource limits.** Per check: 30 minutes of CPU, 4 GiB of address space,
  512 processes, 1024 open files, configurable under `security.limits` and
  capped by the safety floor (7200 s, 16 GiB, 4096, 65536). Address space is
  limited on Linux only (macOS rejects the limit), and the process count only
  inside confinement (outside it the kernel counts every process the user
  owns). A check that runs into a limit is an error, unproven, never a failure
  or a pass.
- **Known limitations.** macOS has no confinement yet (Apple `container` is
  planned). Under `balanced`, an unconfined check still runs as you. Confined
  checks under `balanced` keep network access (the registry allowlist is
  advisory), and with it the host's abstract Unix sockets. The process
  running Reanimator is not itself confined. Treat `--execute` on untrusted
  repositories accordingly; it is off by default.
- **Non-bypassable safety floor.** No configuration layer may loosen verifier
  isolation, remove protected paths (`.reanimator.yml`, workflows, CODEOWNERS),
  or enable automatic merge in v1.
- **Anti-gaming.** A task that modifies the rules of proof cannot use those
  modified rules to approve itself.
