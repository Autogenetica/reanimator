# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **`reanimate owner/repo`**, a second command (ADR-015), experimental. It looks at a GitHub
  project, asks what you want for it, and can bring a Ruby, Rust or Node
  project back to passing its own tests, up to a pull request that you confirm.
  It runs the project in Docker containers, and asks `claude` or `codex` only
  for what updating dependencies did not repair. The agent gets text and
  returns edits; it has no tools.

### Changed

- **`drift` asks for a person when a required check runs another command**
  (ADR-014). It called every such change a rename, so `bundle exec rspec`
  becoming `true` was benign and CI passed it. If you meant the change,
  re-record with `reanimator drift --record`. For an optional check it stays
  benign. The same goes for what an inspection inspects (`target:`), once a
  snapshot has recorded it.
- A check without an `id:` is named by its place in the list, `declared-2`,
  not by a number that changed from one reading to the next. If a snapshot
  recorded one, record it again.
- A snapshot that does not say whether a check was required is refused, with
  how to replace it. It read as optional.

### Fixed

- **`repair` proposes no patch that leaves less proven.** A required check
  that was gone after the patch, or ran something else, did not count against
  it. The contracts before and after are now compared as `drift` does, and
  the run says what may be lost.

## [0.4.0] - 2026-12-28

Reanimator now confines the checks it executes, on Linux and on Apple-silicon
Macs, and refuses to run what it cannot confine. The minor version moves
because runs that passed with 0.3.0 can now be refused or fail, and a check
that chose what to test by an environment variable can pass without testing it.

### Upgrading from 0.3.0

`baseline`, `portfolio` and `gates` run nothing without `--execute`, as
before. `commission` and `repair` always run checks, so what follows about
executed checks holds for them too.

**Every run:**

- **A misspelt or misplaced option is an error,** where it was read as a path.
- **Some contracts that loaded quietly are refused,** such as a waiver that
  expires on `"2030-01-01 10:00:00 +0200"` or two checks with one id, each
  with what to write instead (see Changed).
- **`gates` can fail a job:** it exits 2 for a broken edge, or one that
  `--execute` left unproven, and 1 for a path or family it cannot find.

**Runs that execute checks:**

- **In GitHub Actions on Ubuntu, allow user namespaces first,** or no check
  runs and `baseline --execute` exits 2:
  `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`. In a
  container, checks can be confined only as an ordinary user, and in Docker
  only if it is started with `--security-opt seccomp=unconfined
  --security-opt apparmor=unconfined --security-opt systempaths=unconfined`,
  which loosens that container.
- **On a Mac, either have Apple's `container` ready or allow an unconfined
  run.** Ready means Apple silicon, macOS 26 or later, `container` 1.8.0 or
  later with its services running, the image that Reanimator names pulled, and a
  repository that declares its Ruby (`required_ruby_version`, or `ruby` in the
  Gemfile) with 3.2, 3.3, 3.4 or 4.0 as the lowest version. There is no image
  for another, so a gem that supports `>= 3.1` cannot be confined on a Mac,
  nor run its checks there under `strict` or `local`. Otherwise: `reanimator --allow-unconfined baseline --execute`, the
  flag before the command. A check that runs through Bundler, such as `bundle
  exec rspec`, needs that flag on a Mac either way, and cannot run there under
  `strict` or `local`, which the flag does not loosen. The flag runs the repository's
  code as you, so give it only for code you would run yourself.
- **Do not run Reanimator as root;** confinement cannot be proven there.
- **A confined check no longer sees your home directory,** but for the Ruby
  toolchain in it: a tool in `~/.local/bin` or a cache in `~/.cache` is not
  there. It writes only in its copy of the repository and in a private `/tmp`,
  and on Linux each of its processes gets 4 GiB of address space and 30
  minutes of CPU.
  A check that needs more says so under `security.limits`.
- **No check inherits your environment, so a job that should fail can pass.**
  Only an allowlist is passed. A check that needs a token finds it unset, and
  one that reads which version to test from a variable (`BUNDLE_GEMFILE`,
  `RAILS_VERSION`, `DB`) tests its default in every job of a CI matrix.
  Write the value in the check, one check for each: `run:
  BUNDLE_GEMFILE=gemfiles/x.gemfile bundle exec rspec`. Reanimator warns when
  `BUNDLE_GEMFILE` is set; it cannot know of the others.

`baseline --format json` has two new keys; none is gone. `mode` says in words
how checks were held, and `confinement` in one: `confined` when every check
that ran was, `partial`, `unconfined`, `refused`, or `none` when nothing ran.
Without `--execute` it is `null`. `executed` is `false` where no check could
be held and none ran.

### Added

- **Executed checks are confined to their workspace on Linux** (ADR-010).
  With unprivileged user namespaces, each check runs in its own namespaces:
  the system read-only and its disposable copy the only place a write lands;
  a private `/tmp`, `/var/tmp` and `/dev/shm`; `$HOME` hidden, with the Ruby,
  gem and Bundler directories under it kept read-only; a fresh `/proc` showing
  only its own processes; and nothing it started still running once it ends.
  The command runs as your own uid in a second namespace with no
  capabilities, so it cannot unmount what hides your files. Known credential
  files (`~/.gem/credentials`, `~/.netrc`, ...) stay
  masked even inside kept toolchain directories, and so do the common system
  sockets (Docker, containerd, D-Bus). The account's home is masked even
  when `HOME` is unset or wrong. Only the Ruby toolchain is bound back under
  home. The check gets a `/dev` of its own with only basic devices, and it
  is never PID 1, so the CPU limit's SIGXCPU reaches it. A probe proves every property on the
  host before any check is trusted to it, including the process limit, which
  it runs into rather than reads. As root, confinement is never proven: the
  kernel holds root to no process limit. `strict` and
  `local` now *require* confinement and refuse to execute where it cannot be
  proven (Linux without unprivileged user namespaces, or a Mac without
  Apple's `container`), as they already did for denied egress. **`balanced` and `custom` refuse there too,
  unless you allow it before the command**, as in `reanimator
  --allow-unconfined baseline --execute` (or set
  `configuration.allow_unconfined`). It applies to `baseline`, `portfolio`,
  `gates`, `repair` and `commission`; the
  `Mode:` line then says that checks ran unconfined. On a Mac without
  proven confinement, and for checks that need the bundle, executing needs
  that flag.
- **Reports are printed without a repository's control characters and line
  breaks.** An escape sequence or a line break in a check's id, a waiver's
  reason, a workflow's name or any other value reached the terminal as it was,
  and could rewrite or forge a line, such as the one that says how checks were
  held. Control characters are removed, and a line break becomes a space, in
  annotations too. The job summary's heading is now plain `Reanimator`, with
  the repository's or family's name inside the code block under it, where HTML
  in it does nothing. In GitHub Actions, a warning, `--format json` or
  `contract --export` could also carry a workflow command in its older form,
  `##[error]`, from a file name or a claim. They no longer do. So that no
  value is a line by itself, `families` prints `Family: ` before an id,
  `portfolio` and `drift` print `- ` before a repository, and a `Mode:` that
  differs between repositories comes before their names. A
  long value can still wrap in a narrow terminal (see `SECURITY.md`).
- **A repository cannot supply the tools that confine it.** `unshare`,
  `mount`, `prlimit` and `sh` are found in root-owned system directories, not
  through `PATH`, where a relative entry such as `bin` leads into the
  repository. A Linux host that keeps them elsewhere cannot confine, and says
  so. The `git` Reanimator runs to read a repository is never the
  repository's own either, and runs nothing the repository configures.
- **A declared secret inside the checkout is left out of the disposable
  copy.** It was hidden where it lay and readable in the copy.
- **Executed checks are confined on an Apple-silicon Mac** (ADR-010), through
  Apple's `container` 1.8.0+ on macOS 26+. Each check runs in a Linux arm64
  VM of its own (`container run --rm`) from the official `ruby` image for the
  contract's Ruby floor, pinned by digest in Reanimator's source, and the
  `Mode:` line says it ran on Linux, not macOS. Only the disposable copy is
  shared; the root is read-only; `/tmp`, `/var/tmp` and home are the VM's
  own; the check runs as your uid with no capabilities and no terminal; with
  denied egress the VM has no network (`--network none`), so `strict` and
  `local` can execute on a Mac for the first time. Memory and processes bound
  the whole VM. Its container is killed, deleted and confirmed gone after
  every check, and a host watchdog tears it down within about 2 s if
  Reanimator is killed outright. Reanimator never installs `container`,
  starts it or pulls an image: a missing image is refused with the exact
  `container image pull` command. A probe proves every property, by running
  exactly a check's launch, before any check is trusted to it. A check that
  runs through the repository's bundle is not confined yet (installing gems
  is a later step): it is not run, an error, unless `--allow-unconfined` was
  given under `balanced` or `custom`, and then the `Mode:` line names it.
  The VM is not your Mac: a check that fails in it says so, and with that
  flag it runs once more on the Mac, in a copy of its own, and that result
  stands. One that met a limit or its time does not run again.
- **No check gets your terminal, descriptors or keyring.** Every executed
  check starts in a session of its own with `/dev/null` as input and no
  other descriptor, and on Linux in a new session keyring. So it cannot open
  or write to the terminal you ran Reanimator from, type commands into your
  shell (TIOCSTI), write through a descriptor Reanimator inherited, or read
  your session's keys. What an unconfined check leaves running in its
  process group is ended when it exits, and control characters a check
  prints never reach the report.
- **Stopping Reanimator stops its check.** Ctrl-C and SIGTERM end the check
  before Reanimator exits. On Linux, SIGKILL of Reanimator ends a confined
  check too, through the kernel's parent-death signal.
- **Checks get an environment allowlist, not your environment.** `PATH`,
  `HOME`, locale, `CI` and the Ruby, gem and Bundler settings that choose a
  toolchain pass; tokens, `BUNDLE_<HOST>` credentials, proxies and
  `SSH_AUTH_SOCK` do not. Everywhere, confined or not.
- **Resource limits:** per process, 30 minutes of CPU, 4 GiB of address
  space and 1024 open files, and, when confined, 512 processes and one
  shared tmpfs of 4 GiB per check (on a Mac 4 GiB for the whole VM, of which
  `/tmp` may hold half, and `/var/tmp` and home an eighth each); set under `security.limits` and capped
  by the safety floor. Memory across a check's processes and disk in its
  workspace are not limited, and the `Mode:` line says so. A check that is
  seen to run into one is an `error` naming the limit and the key that raises
  it - unproven, not a failure.
- **`security.secrets`** in `.reanimator.yml` adds paths to hide (`paths:`)
  and environment names to drop (`env:`); it cannot unhide a default.
  Declaring either makes confinement required under every posture, since an
  unconfined check could read a dropped variable from Reanimator's own
  environment. Drift reports a secret no longer hidden, or a raised limit, as
  a policy change.
- **Confined checks no longer see the Bundler and RubyGems credentials
  Reanimator can locate.** In the official `ruby` image `bundle config set
  --local` writes to `/usr/local/bundle/config`, outside `$HOME`, and a
  source token stored there was readable under `strict`. Now:
  - a confined check runs in the copy at the checkout's own path, so the
    original is out of reach, and everything that records that path
    (setup-ruby's `path $PWD/vendor/bundle`, direnv's `GEM_HOME`, a venv)
    goes on working. The check sees `$PWD` as the checkout's path, where it
    was a temporary directory before;
  - Bundler's config files, its cached git sources (whose URL holds the
    token) and RubyGems' gemrc files, wherever Reanimator's environment
    locates them, are covered by read-only copies without credentials;
  - the disposable copy's own (hidden directories, a relative
    `BUNDLE_APP_CONFIG`, links, a `vendor/bundle` git cache included) are
    rewritten the same way.

  Every setting Bundler names, and a local git override, is kept, so
  `bundle exec` still works. Files too large or not text are hidden whole
  rather than read, and nothing is passed through the setup's argument
  list. The probe proves the masks on files it plants. Finding the
  credentials is a search of the places `SECURITY.md` lists, not a wall: one
  that is not found stays readable, so declare what must be hidden.
- **The `Mode:` line says what denied egress and the scratch budget do not
  cover.** An empty network namespace does not stop a connection to a Unix
  socket on the filesystem (`/run/*.sock`) other than the masked system
  ones, and a confined check can still make a user namespace of its own and
  mount a tmpfs there of any size, beyond its scratch space. Both are now
  stated where the run reports what held, and in `SECURITY.md`.

### Changed

- **`gates` exits 2** when an edge broke, or was not proven under `--execute`,
  and says "All family edges hold" only when each was proven. It exited 0.
  A path that is no repository, or an unknown `--family`, exits 1.
- **The command line is read more strictly.** An option that the command does
  not have is refused, where it was read as a path. An option that is on or
  off takes no separate value (`--execute true`), only `=true` or `=false`.
  One that takes a value needs one (`--name ''` and a bare `--format` are
  refused), and none may be a name in the current directory.
- `--format check` and the job summary say how checks were held, or why none
  ran.
  `portfolio --execute`, `gates --execute`, `repair` and `commission` print
  that line too, `repair` and `commission` for the checks before the patch and
  after it where they were held differently.
- `bin/ci` runs its containers with `--security-opt systempaths=unconfined`
  as well, so a check's PID namespace can have its own `/proc`, and the
  stewardship job lifts the runner's user-namespace restriction as the test
  job does, so this repository proves itself confined.

- **Contract inputs that loaded quietly before are now refused**, because
  each one meant something other than what the owner wrote:
  - A blank `run: ""` (or only spaces) ran nothing, exited 0, and read as a
    verified check, so `baseline --execute` reported `ALIVE`.
  - A waiver `expires:` that is not a real date, such as `march` or
    `2030-02-30`, was read by `Time.parse` as a guess that could fall in the
    future. Only a YAML date or time, or a strict ISO 8601 string, is read,
    so a quoted Ruby `Time#to_s` string such as `"2030-01-01 10:00:00 +0200"`,
    which loaded before, is refused too; write `2030-01-01T10:00:00+02:00`.
  - `required:` left blank was read as optional, so the check stopped
    blocking; a `required:` that is not `true` or `false` is refused.
  - Two declared checks with the same id: the later one silently replaced
    the earlier, so `required: false` on a second `smoke` stopped the first
    from blocking. Declaring a profile criterion's id once, to override it,
    still works.
  - Two waivers for the same criterion, which left which one applied to
    their order and expiry.
  - A list or mapping for a waiver's `expires:` was read as whatever date
    first appeared in its printed form (`[2030-12-31]` and
    `{date: 2030-12-31}` both loaded as 2030-12-31).
  - `waivers: {}` and `acceptance: {checks: {}}` were read as empty.
  - A blank `evaluator:` was read as `command`, a blank check `id:` became a
    generated `declared-<number>` id, and a blank `risk_class:` was read as
    `normal`.
  - A blank check `target:` is refused like any other blank name.
  - `agents:`, `upgrades:`, `notifications:` and `family:` that are not
    mappings were ignored; they are refused, as is a family `role:` that is
    not a name.

### Fixed

- **A malformed `.reanimator.yml` is a contract error, not a crash.** A
  waiver written with `criterion:` or `check:` instead of `target:` crashed
  every command with `undefined method 'to_sym' for nil`, and a check whose
  `evaluator:` was a number or a list crashed the same way. Both now stop
  with one line naming the field and what was expected (for example
  `Waiver 2 has no target; name the acceptance criterion it waives with
  \`target:\`. It says \`criterion: boot\`; rename that key to
  \`target:\`.`) and exit 1, as an unknown intent does. So do the siblings
  that crashed with a `TypeError`, `NoMethodError`, `ArgumentError` or Psych
  error:
  - a file that is not a mapping at the top level, such as a bare list or word
  - an `intent:` or `profile:` that is a number or a list
  - `security:` or `autonomy:` that is not a mapping, a security `posture:`
    that is a number, an autonomy level that is blank or not a name, and a
    family `id:` that is a number (which crashed `portfolio` and `gates`)
  - a protected path that is a number
  - waivers or checks that are not a list of mappings, and `acceptance:` that
    is not a mapping
  - a waiver target or check id that is a number
  - a list for `run:`, or `true` or a number, which loaded (the list crashed only under `--execute`)
  - a number or list for a check's `target:` (which crashed a
    `security_evidence` check under `--execute`)
  - a number for `risk_class:`
  - a Ruby symbol such as `evaluator: :command`, which is now named with its
    line and the plain string to write instead, and any other Ruby-specific
    YAML tag
  - a YAML anchor or alias
  - a key YAML does not read as a name, such as `on:` (read as `true`) or a
    number; the message says to quote it.

## [0.3.0] - 2026-12-16

### Changed

- **Alive now needs a verified check that runs the code** (ADR-013). A
  `maintain` or `incubate` repository read `ALIVE` without one in several
  cases: when nothing was required of it (any language Reanimator does not
  infer checks for yet, at `100% (0/0 required)`); when every required check
  was waived; when only the posture's security evidence was required; when
  only inspections were required, such as `rails-legacy`'s README and git
  history; or when only commands that resolve, lint or package the gem
  (`bundle check`, `standardrb`, `gem build`) passed beside a waived test
  suite. Only a `command` or `http_smoke` check that runs the code earns Alive
  now. The profiles' resolve, lint, asset and package commands do not, even
  when the owner re-declares them under the same id; any other command the
  owner declares does. Each of these cases reads `UNPROVEN`. The text report,
  GitHub check, `repair` and `portfolio` say why. When the rate covers no
  check that runs the code, the report marks it `none runs the code`. `verified_vitality_rate`
  is `null` in JSON and `n/a` in text when no required check is left to rate;
  it used to be 1.0. The exit status stays 0, and Sleeping intents are
  unchanged.

### Fixed

- **Developer scripts in `bin/` no longer make a library a CLI.** Any file in
  `bin/` counted as a shipped executable, so `bin/test` (devise), `bin/rails`
  (solid_queue) and even `bin/.gitkeep` (dry-types) gave a library the
  `ruby-cli` profile and an executable check with nothing to run. `exe/` still
  counts as before. A file in `bin/` now counts only when the gemspec's
  `executables` names it, however it adds to the list (`=`, `<<`, `+=`, `push`,
  `concat` and the like), or builds
  the list from `bin/`, and `bindir` is not set elsewhere. The gemspec is
  parsed with Prism, never run. A gem that ships from `bin/`, such as faker,
  thor or sidekiq, now also gets its `--help` boot check. That check runs only
  an executable the gemspec names outright or one named after the gem, never
  a script swept up by `Dir["bin/*"]`.

- **A shallow clone is no longer read as a young repository.** In a default
  GitHub Actions checkout (`fetch-depth: 1`) the one fetched commit was counted
  as the whole history, so every active repository was suggested as a recent
  experiment to `incubate`. A shallow clone's commit count is now unknown, and
  the suggestion says the history was cut short, unless the clone already holds
  enough commits to rule an experiment out. A suggested intent still depends on
  history, so a repository whose `.reanimator.yml` declares no `intent` can read
  differently in a shallow clone; declare the intent, or check out with
  `fetch-depth: 0`, to keep `drift` stable. A preserved repository's "intact
  history" check no longer passes on a shallow clone, or on a repository with
  no commits: it reads missing evidence and, for a shallow clone, asks for
  `fetch-depth: 0`. In JSON, repository metadata gains `shallow`, and its
  `commit_count` is `null` on a shallow clone.

## 0.2.0 - 2026-11-02 (never published)

Cut but never pushed to RubyGems; these changes first ship in 0.3.0.

### Added

- **Escalation delivery** (section 16). `baseline`, `portfolio` and `repair` now
  exit `2` when a human is needed — a required criterion failed or is unproven
  (including checks asked to execute that could not), or a repair produced
  anything but a healthy no-op — keeping
  `1` for Reanimator itself failing, including an unreadable portfolio path.
  Inside GitHub Actions each blocking finding becomes an `::error` annotation,
  each advisory problem a `::notice`, and the check surface is appended to the
  job summary. Reports are printed between `::stop-commands::` markers so
  repository text cannot forge or silence an annotation, and `--format json`
  stays valid JSON.

- **Network egress enforcement** (section 12). A security posture's network rule
  was a label; it is now enforced or refused. Under `strict` and `local`, which
  deny egress, every executed check runs inside an empty network namespace
  (unprivileged `unshare` on Linux) — verified by an outbound connection that
  succeeds outside the namespace and cannot even resolve inside it. Where that
  cannot be enforced, the baseline refuses to execute, marks each command
  criterion `skipped` with the reason, and says so on the `Mode:` line; it never
  runs unprotected. `balanced` stays unrestricted and now says plainly that its
  package-registry allowlist is advisory. Family gates are held to the
  downstream member's posture, and a bounded repair whose baseline did not
  execute stops safely instead of reading the empty result as a clean bill of
  health.

### Changed

- **A gem's shipped executable is discovered as its boot proof.** The
  `ruby-cli` profile's "executable answers --help" criterion now runs the first
  `exe/` entry with `--help` instead of reporting no command, so CLI gems are no
  longer asked to declare what discovery already found. `bin/` developer
  scripts are not offered.
- **`SupportMatrix` catches narrowed support.** It credited any CI Ruby matrix;
  it now compares the declared floor with CI's lowest pinned release across
  every workflow, and a matrix that rose above the floor, or pins no specific
  release, is missing evidence. Workflows are parsed as YAML: every job's
  `strategy.matrix` Ruby list counts, less what `exclude:` removes, plus
  `include:` entries, kept as written; a matrix or exclusion written as an
  expression credits nothing, since it is only known at run time. A single
  job's pinned `ruby-version`, a version file and a reusable workflow are not
  read — as before — so a lint job cannot stand in for the tests. A matrix
  with exclusions is credited nothing when any of its values is an expression.
  A workflow Reanimator cannot read (YAML aliases, which it refuses to expand,
  or invalid YAML) is named in the result but never softens it: the readable
  workflows decide, so a narrowing they prove still blocks, and an aliased
  workflow's Rubies are simply not counted. The declared floor is read from
  every root gemspec, the lowest winning, by **parsing** the gemspec and the
  local files it loads with Prism — never running them (ADR-011; `prism` is
  a new runtime dependency). Every assignment of `required_ruby_version`
  counts, wherever it sits; its value must be a string literal, an array of
  them, `.freeze` on one or `Gem::Requirement.new` of them, and any other
  route to the floor — a constant, an interpolation, `send`, `||=`,
  `instance_variable_set`, a write of `@required_ruby_version`, a method
  named for the floor, code run from a string — makes the floor unreadable,
  reported as missing evidence asking for a literal, never read as "no
  floor". Loads are followed wherever they appear: `require_relative`,
  `Kernel.load`, `autoload`, `File.expand_path` from `__dir__` or
  `__FILE__`, `File.dirname(__FILE__)`/`__dir__` `+ "/x"`, and a bare
  `require` of a name the repository holds only as `lib/<name>` - four
  levels deep, each file read on its own as UTF-8 whatever the locale. A
  load Reanimator cannot follow (a path built at runtime, one leaving the
  repository or passing through a symlink, a name held anywhere else, a
  load reached by name, a bare `load` in the gemspec, which loads another
  gemspec) makes the floor unreadable unless the gemspec itself assigns a
  literal floor. A file it cannot read or parse makes the floor unreadable
  regardless. Each file is parsed in a forked child, so input that
  overflows the parser makes only that file's floor unreadable instead of
  ending the run. Across 1,397 installed
  gemspecs, the reader never gave a higher floor than Ruby nor "no floor"
  where Ruby had one; six gems read as unreadable. A detector that overflows
  the stack is now recorded as a discovery failure like any other crash.
  Exclude keys and values match loosely (case aside, `7.0` as `7`), a job with
  `if: false` is not credited, and — as before — a workflow that only runs on
  manual dispatch is still read. Gemspec requirements written as arrays — on one
  line or several — or `Gem::Requirement.new(...)` are read; `>= 0` sets no
  floor.
- **An unquoted whole-number Ruby in a matrix reads as a bare major.** YAML
  turns `3.0` into a number that Actions renders as `3`, which setup-ruby reads
  as the latest 3.x, so Reanimator now reads it the same way (and `3.10` as
  `3.1`, as YAML does). A snapshot recorded with 0.1.0 may then show `3.0`
  removed and `3` added; quote matrix versions, and re-record the snapshot.
- **Drift snapshots record every workflow's Ruby matrix,** not just the first,
  so drift and the baseline agree. Re-recording a snapshot may show a wider
  matrix than before; that is reported as benign.
- **A web application's boot smoke is `unavailable`, a new status, not missing
  evidence.** Reanimator does not provision a running service yet; the gap is
  its own, so the repository stays Unproven without being asked to act on it.
- **Library warnings go to stderr, one line each,** so `--format json` stays
  parseable and a message quoting repository content cannot become a workflow
  command of its own.
- **A repair with nothing to fix but something unproven escalates** instead of
  reporting a healthy no-op. When the only gap is proof Reanimator cannot
  establish yet, the no-op says so rather than "all required criteria pass".

### Fixed

- **Drift recognises one repository across SSH and HTTPS on github.com,
  gitlab.com and bitbucket.org.** On those forges a snapshot recorded over SSH
  on a laptop is no longer refused when checked from an HTTPS clone in CI. Every
  other remote is compared exactly: off the known forges, users, ports, case,
  `.git` and path anchoring can each name a different repository, so a
  self-hosted forge checked over a different transport is still refused — the
  safe direction — rather than risk reporting "no drift" against another
  repository's snapshot.
- **A criterion whose command disappears is policy drift,** not a benign
  rename, so losing the proof behind an obligation can no longer pass quietly.
- **A detector that crashes blocks the run instead of shrinking the contract.**
  Discovery still keeps going when one detector raises, but a crash used to
  drop its facts as if they had never been there: a crashed Rails or gem
  detector made the profile infer as `generic`, with no required checks, and
  a failing repository read Alive. The failure now travels with the discovery
  result (ADR-012). `discover` lists it under "not read"; `baseline` adds a
  required `discovery_complete` error that no waiver covers and no declared
  check may reuse, so the run cannot be Alive and exits `2`; `drift`, `drift
  --record` and `contract --export` refuse a contract read in part (exit
  `1`); `repair` stops safely; and `support_matrix` names the detector when
  Bundler or GitHub Actions failed; the `contract` review says it was "read in
  part". Inputs that made detectors raise for no good reason no longer do: a
  directory, FIFO or broken symlink where a file was expected reads as
  absent, a `package.json` that is not an object has no scripts, and a
  workflow `strategy` written as one expression - or a `.nan` in a matrix -
  credits nothing rather than crashing.
- **A repository named in another case is read in full.** On a
  case-insensitive filesystem, `baseline /path/SRC/repo` for a repository at
  `/path/src/repo` globbed every file back in its real case, failed to trim
  the root off, and so lost each gemspec: the declared floor vanished and
  `support_matrix` reported nothing to verify. Paths are now globbed from the
  root itself, which also reads a root whose name holds glob characters
  (`br[1]`) - before, it matched nothing there. Every match must now lie
  inside the repository, judged on what the glob returned rather than on the
  pattern: an absolute or `..` path, a brace alternative or escape leading
  out, or a symlink to somewhere outside no longer counts, so a declared
  `documentation_check` target such as `/etc/hosts`, `{/etc/hosts,x}` or
  `../other/README` cannot be satisfied by a file outside the repository. A
  pattern Ruby refuses, such as one with a NUL byte, matches nothing instead
  of ending the run.
- **A symlink out of the repository no longer counts as evidence.**
  `SECURITY.md -> ../elsewhere/SEC`, a `.github` linked to another
  directory, or an `examples/` link out were credited as the repository's own
  security policy, Dependabot configuration and examples. Detectors' and
  evaluators' reads of repository files - `exist?` and `read` as well as
  globs - now require the real path to lie inside the repository; a symlink
  to a file inside it still counts. `.reanimator.yml` and the committed
  drift snapshot are held to the same line: one linked from outside the
  repository is refused with an error rather than read, or written through.
- **Executed checks run only the repository's own files.** The disposable
  copy dereferenced each top-level link, so `spec -> ../elsewhere` became a
  real directory and a check passed on code outside the repository; a
  dangling top-level link crashed `--execute` outright. Links are now copied
  as links, and any link that leads out of the copy - absolute, climbing past
  its root, or through another link, even one that dangles until a check
  writes through it into the original tree - is left out, and so is one
  whose path cannot be resolved, or that climbs back with `..` through
  another link (which a check replacing that link with a directory would
  turn outward). Nested `.git` files - a worktree's or submodule's pointer,
  through which `git commit` in the copy reached the original repository -
  are left out too, and the run warns which paths it left out. A monorepo
  member's link to a sibling outside the repository root, such as
  `vendor/shared -> ../../shared`, is left out as well, and so is a Python
  virtualenv's absolute link to its base interpreter (`.venv/bin/python`), so
  a check that runs a committed virtualenv fails with the warning naming it.
  This keeps a committed link or `.git` file from leading ordinary checks out
  of the repository; it is not isolation - an executed check still runs as
  the invoking user and can write anywhere it chooses (section 12, not
  built), and a nested repository's own `.git` directory can still name an
  outside work tree or object store.

## [0.1.0] - 2026-10-28

### Changed

- **The product is now Reanimator** (ADR-006). The gem name `frankenstein` is
  held on RubyGems by an actively downloaded Prometheus library, so 0.1.0 could
  not ship under it — but the better reason is that Frankenstein names a single
  dramatic act of revival, and this tool does something else: it proves,
  continuously and read-only, that a repository has not quietly rotted. Gem
  `reanimator`, module `Reanimator`, command `reanimator`, contract file
  `.reanimator.yml`, snapshot file `.reanimator-snapshot.json`, environment
  variables `REANIMATOR_*`. Nothing is published yet, so no existing
  installation or contract file is affected.

### Added

- Security posture enforcement (section 12). The posture was a label; it is now
  a decision with consequences. `SecurityControl` registers the controls a
  posture can require - dependency review, secret scanning, static analysis,
  security policy, ownership - each named by **obligation rather than tool**, so
  Dependabot, `bundler-audit` and `actions/dependency-review-action` all satisfy
  "dependency risk is reviewed" and a repository that already solved the problem
  its own way is credited instead of asked to adopt ours.
  `SecurityPosture#obligations` says which controls each posture makes binding:
  `strict` blocks without a security policy, dependency review and secret
  scanning; `local` blocks without secret scanning, because committed secrets
  are the one risk that does not care whose runner it is; `balanced` reports the
  same gaps without blocking; `custom` implies nothing, because "no hidden
  relaxation from a preset" cuts both ways.
- `Evaluators::SecurityEvidence`, a native evaluator that grades one control
  from discovered evidence - so it runs in the read-only default, with no
  execution, and reports a gap as *missing evidence* with the remedy attached
  rather than as a silent pass. Before this, a repository with no security gate
  at all could read **Alive at 100%**: nothing in the contract ever asked.
- `reanimator contract` now states the posture in plain language and lists
  exactly which controls it requires and which it merely reports. Section 12
  asks for security to be part of onboarding rather than a hidden settings page.
- Portfolio drift (section 06 applied to the portfolio of section 04).
  `reanimator drift` now takes several paths and returns a triage list rather
  than one verdict: repositories needing a human first, with the reason for each
  policy change; then repositories that merely changed; then the unchanged; then
  the ones with nothing recorded. `PortfolioDrift` is the value object,
  `Reanimator.portfolio_drift(paths)` the library call, and the exit status is
  still non-zero only when something actually needs a decision.
- `SnapshotStore` decides where a repository's recorded snapshot lives, and is
  the only thing that writes one. The default is **in the repository**,
  committed as `.reanimator-snapshot.json` beside `.reanimator.yml`, so a
  policy change arrives as a diff in a pull request rather than as state hidden
  inside a tool. `--snapshots DIR` keeps them portfolio-side, keyed by
  repository, for repositories you cannot commit a file into.
- `reanimator drift --record` writes the snapshot where it belongs, so neither
  recording nor comparing needs a remembered path any more: `reanimator drift`
  on its own now compares against the committed snapshot when there is one. The
  reports name the command that re-records *this* snapshot rather than a
  generic `--save FILE`.

- Configuration drift (section 06): `ContractSnapshot` records what a
  repository was required to prove at a point in time, and `DriftDetector`
  compares a later resolution against it. Every difference is classified by one
  question — *is less being proven than before?* A narrowed runtime matrix, a
  removed security gate, a dropped required obligation, a widened autonomy
  grant or a fresh waiver are **policy changes** and ask for a human; a renamed
  test command, an added check or a withdrawn waiver are **benign** and do not
  interrupt anyone. The snapshot carries discovered evidence as well as the
  declared file, so drift that never touches `.reanimator.yml` is still seen.
- CLI: `reanimator drift [--since FILE] [--save FILE]`, exiting non-zero on a
  policy change so CI can gate on it. The only file written is the one named
  with `--save`.

- Repository families (section 10): related repositories are treated as a
  compatibility graph rather than isolated targets. `Relationship` carries the
  seven typed edges, `Family` holds members/roles/gates (and parses the section
  10 family-policy shape), and `FamilyInference` derives families from portfolio
  structure - a project with its `-examples` suite, `-example-*` deployment
  samples, `-docs`, or a `<host>-<project>` plugin. Declaration wins over
  inference on both ends of an edge.
- `Family::GateRunner` proves each edge by running the downstream member's own
  check (a smoke script, else its discovered tests) read-only, bounded, and in a
  disposable copy - a candidate change upstream triggers downstream checks
  without opening anything downstream. A failure names **the exact edge that
  broke**, not merely the repository that ran.
- CLI: `reanimator families` and `reanimator gates [--execute] [--family ID]`.

- Waivers (section 09): explicit, attributable, optionally time-bounded
  exceptions declared in `.reanimator.yml`. A waived required criterion is
  recorded as **accepted risk** — not counted as verified, kept out of the
  Verified Vitality Rate, and no longer blocking — while an expired waiver
  fails closed. `Waiver`, `EffectiveContract#waiver_for`,
  `Baseline#accepted_risks`/`#unresolved_required`, and accepted-risk reporting.

- Canonical domain model: lifecycle intent, vitality profiles (Ruby-first),
  discovered facts with provenance and confidence, acceptance criteria, and the
  proof-of-life state vocabulary.
- Read-only discovery with detectors for Bundler, Ruby gems, Rails apps,
  discovered commands, GitHub Actions (CI matrix + security controls),
  repository security controls, forks, operational proof, and relationships.
- Portfolio intake: cohort classification and a recommended onboarding set that
  never preselects everything.
- `EffectivePolicyResolver` and a non-bypassable `SafetyFloor` implementing the
  section 07 precedence rules (owner declaration wins; nothing loosens the
  floor; merge disabled in v1).
- `.reanimator.yml` reader/writer with lossless round-trip.
- Baseline runner with isolated evaluators (command, http-smoke, repository
  integrity, documentation, support matrix), bounded/opt-in execution, and
  proof-of-life assessment.
- Reporters mirroring the specification artifacts: the GitHub Check surface, the
  full baseline report, the Appendix A portfolio baseline, discovery, contract,
  and inventory.
- A Thor CLI (`reanimator inventory|discover|contract|baseline|portfolio`).
- Coding-agent adapters (section 08): a portable `Agents::Adapter` contract, a
  fully working local rule-based agent, and honest hosted-provider stubs
  (Codex/Claude/Amp) that report themselves unavailable until connected.
- Account/organization `AgentConnection` (credentials referenced, never stored)
  and `AgentProfile` with a commissioned readiness verdict.
- Commissioning: a six-step synthetic repair against a disposable fixture,
  graded independently by Reanimator's own evaluators, with verifier
  isolation and anti-gaming (a patch that touches a protected/verifier path is
  refused) enforced structurally.
- Routing (`Routing::Router`): auto, pinned, ordered, task-routed, local-only,
  and manual strategies, each producing a visible explanation; fallback is only
  ever a declared profile that shares the data-handling policy.
- Autonomy ladder and permission model (section 11): `AutonomyLevel`,
  `TaskClass` defaults, and `PermissionModel` that intersects task-class
  defaults with the repository's enabled autonomy and the safety floor.
- CLI additions: `reanimator agents|commission|permissions`.
- Bounded repair (sections 11, 13, 17): `RepairRun` orchestrates baseline →
  obligation → permission check → routing → isolated agent repair → independent
  re-verification → a materialized `ProposedChange` (draft PR), recorded as an
  immutable `Run` in the ledger. It writes nothing to the repository - a
  proposed draft PR is an artifact, and submission is a separate, opt-in step.
- `Obligation` (idempotent, deduplicated), `ProposedChange`, `Run` (section 17
  ledger), and an `Isolation` disposable-workspace helper.
- CLI addition: `reanimator repair`.

### Fixed

- A criterion whose evaluator **errored** no longer reads as proof. `:error` was
  neither "failed" nor "unproven", so a required check that could not be
  evaluated left the repository green - the one outcome a verifier must never
  produce. "We could not tell" is now unproven.
- The layers that contribute obligations - profile defaults, posture security
  controls, owner declarations - are merged by criterion id instead of
  concatenated, so a declared check *replaces* the default it names rather than
  appearing twice alongside it. Precedence follows section 07: the owner's
  declaration wins.
- A portfolio drift run fails closed on a snapshot it cannot read. An
  unreadable or corrupt snapshot is reported as needing review rather than
  counted among the quiet repositories - "we could not tell" is not "nothing
  changed", and corrupting a snapshot file must never be a way to make a drift
  gate pass. A repository with nothing recorded yet is still named without
  failing the gate: that is a first run, not a gap.
- One unreadable repository no longer ends a portfolio run; it becomes a failed
  entry and every other member still reports.

- `reanimator drift --format text` now prints text. With no `--since` it
  described the repository's current obligations in prose instead of emitting
  JSON, which contradicted its own `--format` flag; `--format json` is
  unchanged for machine use.
- A drift report now ends by saying how to accept drift that was intended,
  naming the exact `--save` command - the build log is the only place the
  maintainer is looking.
- Drift comparison fails closed and refuses input it cannot trust. A snapshot
  file is ordinary input, so one that is valid JSON but not a snapshot, or a
  path that is a directory, now fails as a clean error instead of a raw
  `TypeError`/`Errno` backtrace - as does `--save` into a directory that does
  not exist. A waiver whose new expiry cannot be parsed is treated as a policy
  change rather than silently filed as "shortened".
- A recorded `ContractSnapshot` is genuinely immutable: its criteria, paths and
  matrices can no longer be edited after the fact (a bare `freeze` left them
  writable), and recording a contract no longer freezes the live contract.
- Drift identifies a repository by its git origin when both snapshots carry
  one, so two checkouts that merely share a directory name are refused instead
  of reporting the most dangerous possible answer: "no drift".

- Baseline/repair command execution now runs in a disposable copy of the
  repository, never the original working tree (spec section 14), so `gem build`,
  tests, and other checks cannot leave artifacts in the real checkout.
- Bounded commands run as their own process group and terminate the whole group
  on timeout, so a spawned child cannot outlive the bound.
- Protected-path matching is depth-correct: a protected `dir/**` now covers
  nested files (e.g. `.github/workflows/nested/*.yml`) instead of only the top
  level, and allow globs cover nested paths too.
- The `tests` acceptance criterion now carries the provenance of its discovered
  command (a criterion-id/fact-key mismatch previously dropped it).
- Bounded repair proves agent readiness by commissioning before routing, rather
  than assuming readiness from mere availability.
- Robust to non-UTF-8 input: repository files and command output are read as
  scrubbed UTF-8, so a stray byte (or a C/US-ASCII locale) no longer makes a
  detector raise, get swallowed, and silently drop facts.
- `BoundedCommand` caps captured output (1 MiB) so a runaway command cannot
  exhaust memory, while still draining the pipe so the child never blocks.
- Swallowed detector failures now log their exception class and origin, so a
  hidden bug stays diagnosable instead of silently dropping facts.
- `Baseline` answers `failing_required`, `unproven_required`,
  `first_failing_required_criterion`, `result_for`, and `verified_required_ids`,
  removing duplicated result-digging from the repair flow and reporters.

[Unreleased]: https://github.com/Autogenetica/reanimator/compare/v0.4.0...HEAD
[0.4.0]: https://github.com/Autogenetica/reanimator/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/Autogenetica/reanimator/compare/v0.1.0...v0.3.0
[0.1.0]: https://github.com/Autogenetica/reanimator/releases/tag/v0.1.0
