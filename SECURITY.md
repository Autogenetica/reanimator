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
  `unshare` on Linux), with no network interface but loopback. That does not
  cover Unix sockets on the filesystem: a check can still connect to a
  listener on a path such as `/run/*.sock` or `/var/run/*.sock`, other than
  the system sockets confinement masks (below), and the `Mode:` line says
  so. On a Mac, where Apple `container` confinement is proven
  (below), each check's VM has no network but loopback. Where neither can be
  had — a Mac without it, or Linux without unprivileged user namespaces — Reanimator refuses to execute
  and says why, rather than running unprotected. GitHub-hosted Ubuntu 24.04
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
    `~/.config/gem/credentials`, `~/.netrc`, `$GEM_HOME/credentials`, and
    `$XDG_DATA_HOME/gem/credentials`).
  - The check runs in the disposable copy **at the checkout's own path**: the
    copy is mounted over the checkout. So the original, with its untracked
    `.bundle/config` files, its `.git` and its caches, is out of reach, and
    whatever records the checkout's path (a Bundler config, direnv's
    `GEM_HOME=$PWD/.direnv/ruby`, a Python venv's scripts) leads into the
    copy. Where the checkout is `$HOME` itself, the check sees its copy
    there, `~/.ssh` and all. A checkout that holds the workspace, or
    something the setup needs such as `/usr`, stops the check.
  - Links in the checkout that lead outside it (a venv's `python3`, a
    `vendor/bundle` linked to a shared one) lead there for a confined check
    too, and the run names them. They reach only what the check can read
    anyway, and nothing behind them is writable, so a check that writes to a
    `log` linked outside fails there. One that leads to where the check has
    a private directory instead (`/tmp`, the hidden home) is left out, as is
    one that leads to nothing or to a declared secret. None of them
    chooses what is bound back: a toolchain directory that is reached through
    the repository's own files is not. For an unconfined check they are left
    out of the copy.
  - Making the copy happens on the host, before any confinement, and what is
    changed in it is named by the repository. Every change goes through a
    check that refuses a place outside the copy, and links that lead out are
    gone before the first one and put back, for a confined check, after the
    last.
  - `reanimator repair` grades its patch the same way: in a copy with the
    patch applied, in the checkout's place. The agent's own workspace is a
    copy without links that lead out, and no confinement holds the agent.
  - Bundler and RubyGems credentials are left out where Reanimator finds
    them. **This is a search, not a wall.** What is hidden above and below
    (home, the original checkout, declared secrets) is hidden whatever is in
    it. Here Reanimator looks in the places listed, starting from its own
    environment and the repository, and a credential it does not find there
    is as readable to a check as any other file outside home. Where that
    matters, declare the directory in `security.secrets.paths`, or keep the
    credential out of files. It looks in these places and no others:
    - Bundler config files: `$BUNDLE_APP_CONFIG/config`, `$GEM_HOME/config`
      (where the official image's `BUNDLE_APP_CONFIG` points), and the user's
      file (`~/.bundle/config`, or where `BUNDLE_CONFIG`,
      `BUNDLE_USER_CONFIG` or `BUNDLE_USER_HOME` put it). Relative values
      are read against the directory Reanimator runs in. Each is covered by
      a read-only copy that keeps the settings Bundler itself names (`path`,
      `without`, `gemfile`, ...) and a `local.<gem>` override that names a
      directory. Source credentials (`BUNDLE_GITHUB__COM` and the like),
      mirrors and every unlisted key are left out.
    - Bundler's cached git sources under `GEM_HOME`, the gem path,
      `BUNDLE_PATH` (from the environment, those config files or the
      checkout's own, relative or not, and a linked `vendor/bundle`), every
      Ruby under `RBENV_ROOT` or the root behind a `shims` PATH entry, its
      user cache (`~/.bundle/cache`, `BUNDLE_USER_HOME/cache`,
      `BUNDLE_USER_CACHE`), and its plugins' (`plugin/` beside a config it
      reads, or `BUNDLE_USER_PLUGIN`): the bare clone's `url` loses its
      `user:password@`.
    - The repository around the checkout, where it is a package in a
      monorepo, a linked worktree or a submodule: each `.bundle/config`
      above it and at the top of the main checkout or superproject, and each
      repository's git `config`, its submodules' and worktrees' included.
      The rest of those stays readable.
    - RubyGems' gemrc files (`/etc/gemrc` and this Ruby's own, such as `/usr/local/etc/gemrc`, `GEMRC`,
      `~/.gemrc`, `$XDG_CONFIG_HOME/gem/gemrc`), shown as empty. Its
      credentials (`~/.gem/credentials`, `$XDG_DATA_HOME/gem/credentials`)
      are hidden.
    - In the disposable copy, for every check, confined or not: every
      `.bundle/config`, in hidden directories too, and
      `<dir>/<BUNDLE_APP_CONFIG>/config` for a relative one, and any file
      named `config` that starts as Bundler writes one, filtered the same
      way; a link to one is replaced by the filtered file, and what it
      linked to is filtered too, even through a link that leaves the
      checkout and comes back; and each
      git repository under the copy (a `vendor/bundle`'s or
      `vendor/cache`'s bare clones, a nested checkout's `.git`) loses the
      password in its URLs and any `extraheader`. Where Reanimator's
      environment names one of the files above inside the checkout
      (`GEMRC=$PWD/.gemrc`), its copy is treated the same way, and
      credential files are left out.
    - For a confined check, behind each link that leads out of the checkout:
      the same configs and git repositories where the directory it leads to,
      or one directly in it, is a project, a `vendor`, a `vendor/cache` or a
      `vendor/bundle`. No deeper.
    - A file too large (over 64 KiB or 1000 lines), holding a NUL byte, or
      unreadable is hidden whole, or emptied in the copy. One that cannot be
      searched for where Bundler installs (unreadable, over 1 MiB, or naming
      over 100 places) stops a confined check.

    Files outside these places stay readable where the check can read
    anything else. That includes another checkout's `.bundle/config` beside
    this one (`/work/other-repo`) outside `$HOME`. Declare such paths in
    `security.secrets.paths`.
  - The home and credential masks follow the environment Reanimator runs
    with, so a contract that drops `HOME` from the check's environment does
    not switch them off. The account's home from the password database is
    masked too, so an unset or wrong `HOME` does not either. When no home
    can be identified, the check does not run.
  - Only the Ruby toolchain is bound back under home: the Ruby prefix, the
    gem directories, `BUNDLE_PATH`, `RBENV_ROOT`/`RUBY_ROOT` and the root
    behind a `shims` PATH entry. One that passes through the checkout is not:
    the copy holds what is really in it, and a link committed there could
    otherwise name any directory of yours. Nor is one that passes through
    a link in another repository of the run, wherever it leads. Other PATH directories, such as
    `~/bin`, stay hidden.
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
  - The programs that confine a check, and prove it, come only from system
    directories that root owns and no one else can write, never from `PATH`,
    where a relative entry, or direnv's `PATH_add bin`, would find the
    repository's own `bin/sh`. The proofs get none of your environment that
    could change what they run.
  - Besides the checks and what confines them, Reanimator runs one other
    program itself, `git`, on the host and even for read-only commands.
    (Started with `bundle exec`, Bundler runs first and may run its own.) It is found through your `PATH`, skipping
    relative entries and any inside a repository of the run: each one named to
    the command, the one it was started in, and those around them (a linked
    worktree's main one, a submodule's superproject), whichever of them, or
    copy of them, git is asked about. A home that is itself a repository is
    not one of these, being yours. It gets the same
    shortened `PATH`. It is told to run no `core.fsmonitor` and no signature
    check, and to ignore a bare repository committed inside another, so
    neither it nor a helper it runs is the repository's.
  - The proof is of the host alone. It hides the account's home and masks
    what it plants itself, in `/tmp`. It is planned neither from the files in
    that home, which may be links into a repository of dotfiles, nor from
    variables that may name places in the checkout (`TMPDIR` among them), so
    that nothing a repository supplies should decide it. Where it fails, for
    whatever reason, no check runs, unless you passed `--allow-unconfined`.
- **Executed checks are confined on an Apple-silicon Mac** (ADR-010), with
  Apple's `container` 1.8.0 or later on macOS 26 or later, its services
  running and the pinned image pulled. Reanimator never installs `container`,
  starts it or pulls an image; it names the `container image pull` command.
  - Each check runs in a Linux arm64 VM of its own (`container run --rm`),
    not on macOS, and the report says so. The image is the official `ruby`
    image for the contract's Ruby floor (3.2, 3.3, 3.4 or 4.0; with any other
    floor nothing is confined on a Mac), pinned by digest in Reanimator's
    source; a repository cannot choose it.
  - Only the disposable copy is shared, at the checkout's own path. Links
    that lead out of it are left out. Nothing else of the host is: no
    home, credential file, keychain, ssh-agent or socket. The root is
    read-only; `/tmp`, `/var/tmp` and the check's home are its own.
  - The check runs as your uid with no capabilities (an empty bounding
    set), no terminal, `/dev/null` as input and only descriptors 0-2.
  - `container` is found only in a root-owned system directory, never
    through `PATH`. It itself starts with nothing of Reanimator's environment but
    a fixed `PATH`; the check gets the allowlist less every name that holds
    a host path.
  - When a check ends, however it ends, its container is killed, deleted
    and confirmed gone; a container still there makes the check an error.
  - A probe proves each of these, by running exactly the launch a check
    gets, before any check is trusted to it.
  - A check that runs through the repository's bundle is not confined yet:
    installing gems is a later step (ADR-010 decision 7). It is not run (an
    error), unless you passed `--allow-unconfined` and nothing requires
    confinement: then it runs unconfined and the `Mode:` line names it. So
    does any check that fails in the VM, unless it met its time or is seen to have met a limit,
    since the VM is not your Mac and that may be why. It runs in a copy of
    its own, after the checks that had passed in the VM. A check can fail on
    purpose: with that flag, a repository can always have its code run as you.
  - Not limited: disk in the workspace, and in the log that `container` keeps
    of a check's output until its container is removed.
  - Where a container cannot be confirmed gone, nothing more runs in its copy,
    and the copy is left in place and named, not deleted under it.
- **Confinement follows the posture.**
  - `strict` and `local` require it. Where it cannot be proven (a Mac without
    Apple `container` proven, Linux without unprivileged user namespaces, or running as root), Reanimator
    refuses to execute and says why.
  - `balanced` and `custom` confine where it is proven and otherwise refuse
    too, unless you pass `--allow-unconfined` for that run. Neither a
    repository's contract nor an environment variable can give that
    permission, nor a file name that `*` puts on the command line, and it
    overrides neither `strict`, `local` nor declared secrets. It counts only
    before the command (`reanimator --allow-unconfined baseline`), since what
    a glob or a script makes of file names comes after it. Checks then run unconfined, and the `Mode:` line says so, in the
    reports of `baseline`, `portfolio`, `gates`, `repair` and `commission`. Such a check runs as
    you, can read your home directory and Reanimator's own environment
    (`/proc/<ppid>/environ`, `ps eww`), write outside its copy and signal
    your processes, and a process it starts in a session of its own can
    outlive it. As root, it runs as root with full capabilities, and the
    `Mode:` line says that too.
  - A contract that declares secrets (`security.secrets.paths` or
    `security.secrets.env`) requires confinement under every posture.
  - A declared secret inside the checkout is hidden there and left out of
    the copy.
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
  - A confined check's scratch space on Linux (`/tmp`, `/var/tmp`,
    `/dev/shm`, `$HOME`) is one tmpfs of `memory_mb` in total. On a Mac each
    directory is a tmpfs of its own, `/tmp` of half of `memory_mb`, and
    `/var/tmp` and `$HOME` of an eighth each.
  - **Not limited:** memory across a check's processes, a tmpfs a check
    mounts in a user namespace of its own (a confined check may still make
    one, and size it as it likes), and disk written into its workspace.
  - A check seen to have run into a limit, from what it or its virtual
    machine says, is an error, unproven, never a failure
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
  - Filesystem sockets other than those listed above stay reachable, under
    denied egress too: an empty network namespace does not stop a
    connection made through a path. They are not all masked, because a
    check may need one, such as a test database's socket under
    `/var/run/postgresql`.
  - The process running Reanimator is not itself confined.
  - Treat `--execute` on untrusted repositories accordingly; it is off by
    default. Never combine it with `--allow-unconfined` for a repository you
    would not run yourself: its code then runs as you.
  - Ruby reads `RUBYLIB` and `RUBYOPT` before Reanimator starts, as for any
    Ruby program. Where a repository's `.envrc` or your shell points them into
    a repository, its code runs as you with every command, `--execute` or
    not. Approve no `.envrc` that sets them for a repository you do not trust.
  - A report quotes the repository: ids, claims, reasons, names. Control
    characters are removed, line breaks become spaces, and every line starts
    with a word or mark of the report's own, but a long value wraps in a narrow terminal, and what
    follows can look like a line, or be made to look different by characters
    that change the direction of text. Exit statuses and `--format json` do
    not depend on how a line looks.
- **Non-bypassable safety floor.** No configuration layer may loosen verifier
  isolation, remove protected paths (`.reanimator.yml`, workflows, CODEOWNERS),
  or enable automatic merge in v1.
- **Anti-gaming.** A task that modifies the rules of proof cannot use those
  modified rules to approve itself.
- **`reanimate` runs projects you do not know in containers.** They share one
  Docker volume with the project and a home of its own, which is removed at the
  end, and can read, not write, a temporary checkout of it. They have no
  capability, and limits on memory, processors and processes, but not on disk.
  Installing has the network, and with it the services your containers can
  reach, which with some versions of Docker includes those that listen only on
  your own machine; the tests have none. Docker's proxy settings are not passed
  on, as they can hold a password. This is Docker's isolation and no more: the
  kernel is shared with the machine, or virtual machine, that Docker runs in.
- **Its agent gets text and no tools.** What a project says can still mislead
  its judgement, so its edits are data: applied inside the copy, refused where
  they remove or change an assertion of a common kind, and judged by the suite. It does
  not know every way to check something, so a change to a file that holds tests is
  pointed out to the person who decides. The project's file names, source and
  test output are sent to the maker of the agent you choose; a private
  project's only after an answer given in person.
