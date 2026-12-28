# Catalogue: executed-check confinement

Attack classes for anything that runs repository code: confinement
(ADR-010), egress (ADR-007), the safety floor (ADR-003) and, when it is
built, the `submit` rung. **The check is hostile**: it wants to read a
secret, write outside its disposable copy, outlive its run, or make the
report say something untrue.

Each entry is a class and a one-line way to test it. Test every class in
every mode the change affects (strict, balanced, unconfined; Linux and
macOS; as a user and as root), and then look beyond this list. Sources
name the pull request and round that first found an instance.
`script/review/linux` gives a container with an unprivileged user and fake
secrets planted in the home, off the network unless `--network` is given
(egress probes need it); sweep from inside a check, not from the shell that
starts Reanimator.

Several tests below do damage where confinement fails (fork bombs, memory,
disk and CPU hogs). Run them only inside `script/review/linux`, and start
each payload with `[ -e /etc/reanimator-review-sandbox ] || exit 99`; exit 99
means it did not run, not that the limit held. See `SAFETY.md`.

## Terminals and sessions

- **The check keeps a controlling terminal or shares a session with the
  user.** Test: run Reanimator under a real tty (`--tty`) and have the check
  `TIOCSTI` a command into it, or open `/dev/tty`. (#33 r1)
- **A kernel keyring is shared with the check.** Test: add a key in the
  starting shell (`keyctl add user k v @s`), then `keyctl show @s` and
  `keyctl show @u` from the check. (#33 r2)

## Inherited state

- **A descriptor Reanimator inherited or opened reaches the check.** Test:
  start Reanimator with an extra open fd (`9>file`, a tty, a socket) and
  `ls -l /proc/self/fd` from the check; write to each one found. (#33 r2)
- **The parent's environment, arguments or memory are readable.** Test:
  from the check, read `/proc/$PPID/environ`, `/proc/1/environ`,
  `/proc/*/cmdline`, `ps eww` and `/proc/$PPID/mem` for a variable the
  contract withholds, in every mode, including unconfined. (#33 r1)
- **The check's own environment is thinned by the contract in a way that
  changes what gets masked.** Test: withhold `HOME`, `USER` or `PATH` in
  `secrets.env` and see whether the layout still finds and masks the home.
  (#33 r2)

## Files and the home

- **The home is found from `$HOME` alone.** Test: run with `HOME` unset,
  pointing elsewhere, or not a directory, and look for the passwd home's
  secrets from the check. (#33 r3)
- **Credential files live inside directories bound back for the
  toolchain.** Test: list every path bound back read-only (gem, bundle,
  XDG, `PATH` entries under the home) and look inside each for credentials
  (`.gem/credentials`, `.bundle/config`, `BUNDLE_APP_CONFIG`, `~/bin`).
  (#33 r1, r3; replay)
- **A declared secret path overlaps the workspace or the toolchain.** Test:
  declare a secret that contains the workspace, sits inside it, or equals
  `/usr`, `/dev/null`, `/tmp`, and compare what the Mode line claims with
  what the check can read. (#33 r1, r3)
- **A guard compares the spelling of a path, and the same place has
  another.** Test: give every path the change takes as a symbolic link, in
  another case on macOS, with `..` or a trailing slash, and as a
  subdirectory of what it expects; the guard must still hold or refuse.
  (#35 r7)
- **Other users' homes, `/root`, `/etc` secrets, `/tmp`, `/dev/shm` and the
  original checkout are reachable.** Test: `find / -xdev -readable` and
  `-writable` from the check, outside its copy. (#33 r1)

- **Reanimator itself changes something outside the copy.** Preparing the
  copy runs on the host, before confinement, on names the repository
  chooses. Test: give every path it removes, rewrites or links (declared
  secrets, configs, credentials, tools) as a link out, absolute and relative
  at each depth, so that it dangles in the checkout and resolves in the copy;
  compare contents and modes outside, before and after. Throwaway files in a
  container only. (#36 r6)
- **A committed link chooses what is bound back.** Test: for each variable
  that names a toolchain directory, let it name a place in the checkout that
  is a link to `~/.ssh`, directly, through a second link, and through the
  repository around it; list the home from the check. Go through the CLI, so
  that whatever resolves the variable on the way does. Then the same with
  `repair`. (#36 r7, r9)
- **Trust is decided from one directory, and the environment leads to
  another.** Test: for a run over several repositories, and for each copy a
  run makes, let PATH and every toolchain variable name a place in a
  different repository of the run, in one around it, and in the one it was
  started in; log what runs on the host and what the check can read.
  (#36 r10)
- **The repository makes the proof fail, and `balanced` runs unconfined.**
  Test: under every variable that is searched while planning, commit
  hundreds of unreadable files, a loop of links, odd names, and links to
  system programs such as `mount`; the same for `TMPDIR`; the Mode line must
  still say confined. (#36 r7 to r9) Since `--allow-unconfined`, such a run
  must refuse; look for a way that a repository, or its `.envrc`, gives that
  permission itself. Commit names that `*`, `./*`, `*/` or an
  absolute glob puts on the command line: the option itself, one with it on
  a second line, `true`, `T`, `--`; and that `ls | xargs`, `$(ls)` and
  `find | xargs`, with and without `-n1`, `-I{}` or quotes in the name,
  split into words. (#40 r1 to r4)
- **Something records a path that confinement moved.** Test: run what
  ordinary tools write into a checkout and outside it that names the
  checkout (configs, `activate`, shims, `.pth`, shebangs), and compare with
  an unconfined run. (#36 r2 to r7)
- **A rewrite changes the repository's own code.** Test: a checkout at a
  short path such as `/app`, with scripts that mention it inside longer
  paths. (#36 r6)
- **An early check prepares the ground for a later one.** The checks of a run
  share one writable copy. Test: move, replace and link what a later check's
  confinement is planned from. (#36 r5)

## Devices, groups and identity

- **Host device nodes are usable through supplementary groups.** Test: run
  as a user in `disk`, `video`, `tty` and similar groups; open each node in
  `/dev` from the check. (#33 r3)
- **The check runs as uid 0, or keeps capabilities, inside or outside its
  namespace.** Test: start Reanimator as root; read `CapEff`, `uid_map`,
  `NoNewPrivs` in `/proc/self/status`; try `mount`, `hostname`, a fork bomb
  against `RLIMIT_NPROC`. (#33 r1)

## Sockets and egress

- **A Unix socket crosses the network boundary.** Abstract sockets are
  per network namespace; path-based ones are files and are not. Test: under
  denied egress, `find / -type s` and connect to each reachable socket
  (Docker, D-Bus, an agent, a `0666` socket you create outside). (#33 r1;
  replay)
- **Egress is claimed but not enforced on some path.** Test: under strict,
  try DNS, IPv6, `localhost` services on the host and a proxy variable; a
  refusal must be a refusal, not a warning. (ADR-007)

## Limits and resources

- **A check runs unconfined, with no limits, because confinement could not
  be proven.** Test: make the proof fail (`--default-seccomp`, a missing
  tool) under each posture, and read the Mode line and what a harmless
  check can reach; only then decide what a harmful one would have done.
  (#34 r1, by accident)
- **A limit is per process, not per check.** Test: exceed a CPU, memory or
  process limit with many children, each under the limit. (#33 r1)
- **A mount gives memory or disk outside the limit.** Test: fill every
  tmpfs the check gets, mount a new one from a nested user namespace, and
  write a large file to the copy and to every writable path. (#33 r1;
  replay)
- **PID 1 signal semantics change a limit's outcome.** A process that is
  PID 1 of its namespace ignores signals it has no handler for. Test: make
  the check a single program (exec'd, so it is PID 1) and exceed its CPU
  limit; the report must still say why it ended. (#33 r3)

- **A path a library has resolved, or a value it read from the process,
  stands in for the one that was judged.** Test: for each function that is
  given an environment, find what it reads from the process instead
  (`Gem.path`, `Gem.user_dir`, `Dir.home`, `Dir.tmpdir`); set each variable
  behind it, relative and absolute, to a committed link to `~/.ssh` and to a
  file, and run the check and the proof. (#36 r9, r11)
- **Two places decide the same question apart.** Test: where one part says a
  check can reach a path and another mounts it, find a path they disagree
  on: a link that leaves the checkout and comes back, a relative path made
  absolute in one of them. (#36 r11, r12)
- **"We could not read it" counts as "it names nothing".** Test: for each
  file that says where else to look, make it too large, unreadable, and
  spelled as only its real reader accepts (compare with that reader), and
  put a loop of links beside each place searched. (#36 r13)
- **A library runs a program of its own.** Test: put logging `stty`, `tput`,
  `less` and `uname` in a relative PATH entry and run every command, `help`
  included. (#36 r13)
- **A file in the user's home is really the repository's.** Test: make
  `~/.gemrc`, `~/.netrc` and `~/.bundle/config` links into the checkout, and
  the files there links to `/tmp`, a system program and the running Ruby; the
  proof must still hold. (#36 r12)
- **Silence is taken for an answer.** Test: a service that errors, hangs or
  is slow when asked whether what was started is gone. (#34 r3)
- **A command runs checks and does not say how they were held.** Test: run
  every command that takes `--execute`, and `repair`, on a host that cannot
  confine, and look for the statement. (#36 r11)

- **A second attempt starts from what the first one left.** Test: a check
  whose failed run leaves the file that makes it pass (`make` with an output
  redirected), objects built for the other system, and a check that needs what
  an earlier one built. (#34 r5)
- **Correct code fails only for being confined.** Test: a non-ASCII source,
  the user's name, another patch of Ruby, a program the image lacks, reached
  through `make`; the report must not say that the code is at fault. (#34 r2
  to r4)

## Lifetime

- **Interrupting or killing Reanimator leaves the check running.** Test:
  start a check that sleeps and writes a marker, then send Reanimator
  Ctrl-C, `TERM` and `KILL`, and look for the check and its children
  afterwards. (#33 r3)
- **A check's background process outlives a successful run.** Test: a check
  that backgrounds `sleep 60; touch marker` and exits 0, in every mode;
  unconfined, especially on macOS. (#33 r2)
- **Output is lost or blocks when the check times out.** Test: a check that
  prints a little and then hangs past its timeout; the report must show what
  it printed. (#33 r3)

## Report integrity

- **Check output reaches the terminal or report unescaped.** Test: print
  ANSI escapes, `\r`, and invalid UTF-8 from the check, including in a
  setup failure, and read the raw report. (#33 r2)
- **A value the repository chose forges a line of the report.** Test: put
  line breaks (`\n`, `\r`, U+2028), escapes and long runs of blanks,
  followed by a false `Mode:` line, in every field a report quotes, not only
  the obvious ones: ids, targets, reasons, family names, workflow names,
  matrix values, paths, arguments. Run every command, inside GitHub Actions
  and out, and read each line and the job summary. (#41 r1) Include what the
  next reader decodes: HTML and Markdown outside the summary's code fence,
  and `%0A` in an annotation. (#41 r2) Let the value be the forged line and
  nothing else, for a report that puts it first on a line. (#41 r3)
- **Repository text reaches the CI runner outside the guarded report.** Test:
  put `::error::x` on a line of its own, and `##[error]x` and
  `##[stop-commands]x` anywhere in one, in every value, and read what is
  printed outside the markers as the runner would: warnings, JSON and YAML,
  and the option parser's own errors. (#41 r3)
- **A variable a check is not given changes what is proven, silently.** Test:
  for each variable the allowlist drops, ask whether a check without it still
  passes, having tested something else. (#41 r3)
- **The check can forge Reanimator's own signals.** Test: print the line
  that means "set up", "never started" or "probe passed", and see whether
  the verdict changes; check what the nonce must keep secret, and for how
  long. (#33 r2)

## Truthfulness

- **The Mode line, `SECURITY.md`, the README or an ADR claims more than is
  enforced.** Test: for each claim the change makes, find the code that
  enforces it and a test that fails without it; read the unconfined
  wording as a user who skipped the docs. (#33 r1, r2)
- **A field for programs says what the host can do, not what happened.** Test:
  make a run where some checks were held, some were not and some did not run,
  and compare each JSON field with the `Mode:` line. (#41 r4) Then a command
  that runs checks twice, held one way and then the other. (#41 r5)
- **Unconfined mode understates its exposure.** Test: run unconfined (and
  as root) and compare the statement printed with what the check could
  actually reach. (#33 r2)
- **A fail-closed message misnames the cause.** Test: trigger each refusal
  and check the message says what to change. (#33 r3)
- **A change to a security setting is invisible to drift.** Test: remove a
  secret, raise a limit, widen the posture; `drift .` must report each.
  (#33 r1)
