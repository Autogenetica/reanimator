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
  `unshare` on Linux), leaving only loopback. On a Mac, where Apple `container`
  confinement is proven (below), each check's VM has no network but loopback
  (`--network none`). Where neither can be had — a Mac without it, or Linux
  without unprivileged user namespaces — Reanimator refuses to execute and
  says why, rather than running unprotected. GitHub-hosted Ubuntu 24.04
  runners restrict these namespaces by default; run
  `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0` before
  Reanimator to enforce rather than refuse; the same setting lets checks be
  confined (below). Under `balanced` the network is
  not restricted: its package-registry allowlist is advisory, and every executed
  baseline says so.
- **No terminal, descriptor or keyring of Reanimator's, for every executed
  check.**
  - Each check starts in a new session with `/dev/null` as input, so it
    cannot open the terminal Reanimator was started from and inject
    keystrokes into the user's shell (TIOCSTI).
  - Every other descriptor Reanimator holds is closed, so one it inherited
    without close-on-exec cannot reach the check.
  - On Linux the check joins a new, empty session keyring.
  - Whatever an unconfined check leaves in its process group is ended when
    it exits.
  - If Reanimator is interrupted (Ctrl-C) or terminated, the check is ended
    first. On Linux, if Reanimator is killed outright (SIGKILL), the kernel
    ends the check's first process, and with it a whole confined check. On
    macOS a host watchdog tears a confined check's VM down within about 2 s
    of SIGKILL (measured: 0.5 s). An unconfined check's own children survive
    that, on either.
  - A timed-out check's output up to the bound is kept.
  - Text a check prints, or a contract's command holds, has its control
    characters removed before it reaches a report.
- **Executed checks are confined on Linux** (ADR-010). This needs
  unprivileged user namespaces and an ordinary user: Reanimator refuses to
  confine as root.
  - Each check runs in its own user, mount, PID and IPC namespaces.
  - Every mount is read-only except its disposable copy.
  - `/tmp`, `/var/tmp`, `/dev/shm` and `$HOME` are replaced by one private
    tmpfs. Only the Ruby, gem and Bundler directories under `$HOME` are
    bound back, read-only, and known credential files in them are masked
    again (`~/.gem/credentials`, `~/.local/share/gem/credentials`,
    `~/.config/gem/credentials`, `~/.bundle/config`, `~/.netrc`,
    `$GEM_HOME/credentials`).
  - The home and credential masks follow the environment Reanimator runs
    with, so a contract that drops `HOME` from the check's environment does
    not switch them off. The account's home from the password database is
    masked too, so an unset or wrong `HOME` does not either. When no home
    can be identified, the check does not run.
  - Only the Ruby toolchain is bound back under home: the Ruby prefix, the
    gem directories, `BUNDLE_PATH`, `RBENV_ROOT`/`RUBY_ROOT` and the root
    behind a `shims` PATH entry. Other PATH directories, such as `~/bin`,
    stay hidden.
  - The check gets a `/dev` of its own with only `null`, `zero`, `full`,
    `random`, `urandom`, `tty`, its own terminals and `/dev/shm`, so no
    device node is reachable through the user's groups.
  - The check is never PID 1 of its namespace, so signals such as SIGXCPU
    reach it as they would anywhere.
  - The user's runtime directory is masked, and so are the sockets of
    Docker, containerd, Podman, the D-Bus system bus, systemd and snapd.
  - It gets its own terminals (devpts) and a fresh `/proc` showing only its
    own processes.
  - Every process it started ends when it ends.
  - The command runs in a second, inner user namespace as the invoking
    user's own uid with no capabilities, so it cannot unmount a mask or
    remount anything writable.
  - A probe proves each of these on the host, once per process, before any
    check is trusted to it. For the process limit, the probe starts more
    processes than it allows and counts what ran.
- **Executed checks are confined on an Apple-silicon Mac** (ADR-010), with
  Apple's `container` 1.8.0 or later on macOS 26 or later, its services
  running and the pinned image pulled. Reanimator never installs `container`,
  starts it or pulls an image; it names the `container image pull` command.
  - Each check runs in a Linux arm64 VM of its own (`container run --rm`),
    not on macOS, and the report says so. The image is the official `ruby`
    image for the contract's Ruby floor, pinned by digest in Reanimator's
    source; a repository cannot choose it.
  - Only the disposable copy is shared. Nothing else of the host is: no
    home, credential file, keychain, ssh-agent or socket. The root is
    read-only; `/tmp`, `/var/tmp` and the check's home are its own.
  - The check runs as your uid with no capabilities (an empty bounding
    set), no terminal, `/dev/null` as input and only descriptors 0-2.
  - `container` itself starts with nothing of Reanimator's environment but
    a fixed `PATH`; the check gets the allowlist less every name that holds
    a host path.
  - When a check ends, however it ends, its container is killed, deleted
    and confirmed gone; a container still there makes the check an error.
  - A probe proves each of these, by running exactly the launch a check
    gets, before any check is trusted to it.
  - A check that runs through the repository's bundle is not confined yet:
    installing gems is a later step (ADR-010 decision 7). Under `strict` and
    `local` it is not run (an error); under `balanced` it runs unconfined and
    the `Mode:` line names it.
- **Confinement follows the posture.**
  - `strict` and `local` require it. Where it cannot be proven (a Mac
    without Apple `container` proven, Linux without unprivileged user
    namespaces, or running as root), Reanimator refuses to execute and says
    why.
  - `balanced` and `custom` confine where it is proven and otherwise run
    checks unconfined, and the `Mode:` line says so. Such a check runs as
    you, can read your home directory and Reanimator's own environment
    (`/proc/<ppid>/environ`, `ps eww`), write outside its copy and signal
    your processes, and a process it starts in a session of its own can
    outlive it. As root, it runs as root with full capabilities, and the
    `Mode:` line says that too.
  - A contract that declares secrets (`security.secrets.paths` or
    `security.secrets.env`) requires confinement under every posture.
  - A declared secret that holds the check's workspace stops the check with
    an error.
- **Environment allowlist, everywhere.** Executed checks receive only `PATH`,
  `HOME`, `USER`, `LOGNAME`, locale (`LANG`, `LANGUAGE`, `LC_*`), `TERM`, `TZ`,
  `CI`, `NO_COLOR`, `SSL_CERT_FILE`/`SSL_CERT_DIR`, and the Ruby, gem and
  Bundler settings that select a toolchain (`GEM_*`, `RUBY*`, `RBENV_*`, and
  named `BUNDLE_*` settings, never `BUNDLE_<HOST>` credentials). Tokens,
  proxy settings, `SSH_AUTH_SOCK` and `TMPDIR` are not passed. A contract can
  drop more names (`security.secrets.env`) and cannot add one back. This
  filters what the check is given; it does not stop an unconfined check
  reading Reanimator's own environment (above), and Reanimator does not
  scrub its own, since those interfaces show the environment it was started
  with.
- **Resource limits.** 30 minutes of CPU, 4 GiB of address space and 1024
  open files per process, and, when confined, 512 processes per check.
  Configure them under `security.limits`; the safety floor caps them (7200 s,
  16 GiB, 4096, 65536).
  - Confined on a Mac, memory bounds the whole check: its VM and its
    container's `memory.max` are `memory_mb`, its scratch directories
    included; address space is not limited separately. It gets 4 CPUs.
  - Address space is limited on Linux only (macOS rejects the limit).
  - The process count applies only inside confinement (outside it the
    kernel counts every process the user owns).
  - A confined check's scratch space (`/tmp`, `/var/tmp`, `/dev/shm`,
    `$HOME`) is one tmpfs of `memory_mb` in total.
  - **Not limited:** memory across a check's processes, and disk written
    into its workspace.
  - A check that runs into a limit is an error, unproven, never a failure
    or a pass.
- **Known limitations.**
  - On a Mac, confinement is Apple `container`'s VM boundary: a check can
    reach what the runtime exposes to its guest (vsock, virtio), and the
    image's setuid programs can give euid 0 in the VM, though no
    capability. Under `balanced` the VM has the container network: the
    internet, other containers, and services on the Mac that listen on its
    gateway. macOS CI runners mostly refuse (no nested virtualization).
  - Under `balanced`, an unconfined check still runs as you, and a process it
    starts in a session of its own can outlive it, as can its processes when
    Reanimator is killed outright.
  - The names of the user's kernel keys stay visible in `/proc/keys`; a key
    whose permissions let its owner read it can be read by a check.
  - Confined checks under `balanced` keep network access (the registry
    allowlist is advisory), and with it the host's abstract Unix sockets.
  - Filesystem sockets other than those listed above stay reachable.
  - The process running Reanimator is not itself confined.
  - Treat `--execute` on untrusted repositories accordingly; it is off by
    default.
- **Non-bypassable safety floor.** No configuration layer may loosen verifier
  isolation, remove protected paths (`.reanimator.yml`, workflows, CODEOWNERS),
  or enable automatic merge in v1.
- **Anti-gaming.** A task that modifies the rules of proof cannot use those
  modified rules to approve itself.
