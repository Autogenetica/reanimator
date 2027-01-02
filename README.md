# Reanimator

**Turn repository intent into a verified, low-friction stewardship contract.**

An [Autogenetica](https://autogenetica.ai) system for self-maintaining software.

> The first successful Reanimator run should prove something useful without
> changing a single line of code.

Reanimator reads a repository, infers what *healthy* means for it, and proves
that health **read-only** — before any coding agent or write permission is ever
involved. It classifies lifecycle intent, discovers a vitality contract from
evidence, resolves an effective policy against a non-bypassable safety floor,
and produces a proof-of-life baseline.

This gem implements the read-only foundation of the
[Onboarding & Configuration Specification](#specification-coverage): delivery
slices 1–2 (inventory & intent, discovery & baseline) plus the canonical schema
and effective-policy resolver. It is the "trustworthy heartbeat" the spec says
to ship before building an autonomous surgeon.

## Installation

```ruby
# Gemfile
gem "reanimator"
```

```console
$ bundle install
# or, standalone:
$ gem install reanimator
```

Requires Ruby >= 3.3.

## Bring a project back: `reanimate owner/repo` (experimental)

> **Experimental.** It does not know every way to lay out a project, and can
> take a healthy one for broken. Read what it shows before you agree to it. If
> it got a project wrong, please open an issue with its name.

```console
$ reanimate me/widget
Project: me/widget - Widgets

  Language:  Ruby
  Activity:  a person last changed it 3.9 years ago
  Tests:     present
  CI:        set up, but GitHub holds no result for the newest commit
  Release:   0.1.2 on RubyGems, 5.9 years ago; 16 changes since then NOT released
  Waiting:   0 issues, 1 pull request (the oldest from 3.8 years ago), 44 security alerts
  Works now: not known yet; nothing was run

What do you want for it?
  1. Bring it back to active development (suggested)
  2. Keep it working, nothing new (not built yet)
  ...
```

One command and a conversation, for Ruby, Rust, and TypeScript or JavaScript.
It looks, asks what you want, does it, and asks again before anything is
proposed on GitHub. So far it can carry out the first path up to a pull request; the
rest is in [issue 44](https://github.com/Autogenetica/reanimator/issues/44).

1. **Look.** It asks GitHub through your own `gh`, and for a public project
   the language's registry. Nothing is cloned and nothing of the project is run.
2. **Find out whether it works.** Its own tests run in Docker containers that
   hold a copy of it and nothing else of your machine. Installing has the
   network, as it must, and can reach what your containers can, which may
   include services on your own machine. It does not get a proxy from your
   Docker settings. The tests have no network.
3. **Try what needs no judgement,** which is updating its dependencies.
4. **Ask your agent for what is left,** `claude` or `codex`, with your own
   login. It is sent, as text, the failure, the files that the failure names,
   the names of all the project's files, its manifests and test helpers, and
   any file it then asks for, and answers with edits as text. It has no tools, because what it reads is a stranger's.
   Edits that remove or change an assertion, or skip a test, are refused, where they are of
   a common kind; files that hold tests, or are likely to decide which
   tests run, are marked. No list of those is complete, so look at each file.
5. **Prove it** by running the suite from the change alone, 60 times or for a
   minute and a half, whichever comes first, and say how often it passed. Fewer tests
   than ran before are no proof. Before it proposes anything, it makes sure that the project still fails without the change.
6. **Propose it,** when you say so, as one pull request. A change you do not
   propose is kept in `~/.local/state/reanimate` and offered the next time.

It needs Docker, `git` and `gh`, and leaves the image of the language
(`ruby:3.4`, `rust:1` or `node:24`) in Docker. Node projects that use yarn, pnpm
or bun, and projects with submodules, are not supported yet. Rust projects are
tried on the toolchain of the image, not on one that they pin. Containers share the kernel of the
machine or virtual machine that Docker runs in, so this is for projects you
would consider running, not for malware.

## The onboarding path, on the command line

Every command is **read-only by default** and maps to an onboarding stage.

### 1. Classify before acting — `inventory`

```console
$ reanimator inventory ~/src/*
Portfolio inventory — 12 repositories
Recommended for onboarding: agentic, claude_memory, eliza

Active original repositories → suggest maintain:
  - agentic — Active original repository with recognizable structure.
Forks → suggest upstream:
  - langchainrb — The repository is a fork; defaulting to upstream observation.
```

Reanimator never preselects every repository — it recommends a small,
high-confidence set that can reach a useful baseline quickly.

### 2. Find proof before asking for policy — `discover`

```console
$ reanimator discover
Suggested profile: ruby-gem (high) — A gemspec indicates a published gem.

ecosystem:
  [high] Packaged and released as a Ruby gem.  ← widget.gemspec (file_present)
commands:
  [high] Tests run with RSpec.  ← .rspec (command_inference): bundle exec rspec
support matrix:
  [medium] Declared Ruby support: >= 3.1.0.  ← widget.gemspec (version_pin): >= 3.1.0
```

Every discovered fact carries its **provenance and confidence**, so the tool can
always answer *"Why does Reanimator believe this?"*

### 3. Review the effective contract — `contract`

```console
$ reanimator contract
Effective contract — codenamev/widget
Intent:   maintain (provisional)
Profile:  ruby-gem (inferred) — A published Ruby gem: resolves, tests, lints, and builds.
Autonomy: observe=automatic  diagnose=automatic  repair=disabled  submit=disabled  merge=disabled

Security posture: balanced
  Approved package-registry network, hosted agents allowed, patch submission permitted, no major automatic repair.
  Required: none
  Advisory: dependency review, secret scanning, security policy

Criteria (* = required):
  * tests: Test suite passes. — bundle exec rspec
    security-dependency-review: Dependency risk is reviewed automatically. — security_evidence
  ...
Protected paths (elevated review to change):
  - .reanimator.yml
  - .github/workflows/**
```

Export a minimal, round-trippable `.reanimator.yml`:

```console
$ reanimator contract --export
version: 1
intent: maintain
profile: ruby-gem
```

### 4. Measure a proof-of-life baseline — `baseline`

Read-only by default (native checks run; commands are *planned*):

```console
$ reanimator baseline
State:   UNPROVEN — A claim exists but sufficient executable evidence is absent or stale.
Mode:    read-only (planned)
```

Opt in to bounded execution to actually prove life:

```console
$ reanimator baseline --execute
State:   ALIVE — All due obligations have fresh passing evidence and no unapproved blocking risk.
Mode:    executed (bounded, read-only; network not restricted; the balanced posture's package-registry allowlist is advisory; confined to its workspace by Linux namespaces, proven on this host: read-only system, a copy in the checkout's place, the rest of home and declared secrets hidden, the Bundler and RubyGems credentials Reanimator can locate from its environment and the repository left out, private /tmp, only basic devices, no terminal, no capabilities, no process outlives its check or Reanimator; limits per process 1800s CPU, 4096 MiB address space, 1024 open files; per check 512 processes, 4096 MiB of scratch space; not limited: memory across processes, a tmpfs a check mounts in a user namespace of its own, disk in the workspace)
Verified Vitality Rate: 100% (3/3 required)
  ✓* tests: Test suite passes. — bundle exec rspec (1.69s)
  ✓* build: Gem builds. — gem build widget.gemspec (0.32s)

NO SOURCE CHANGES WERE MADE
```

Execution is held to the security posture, and the `Mode:` line says how:

- **Network.** Under `strict` or `local`, which deny egress, every command runs
  inside an empty network namespace (unprivileged `unshare` on Linux), or on a Mac in a
  VM with no network (Apple `container`, below). On Linux, Unix
  sockets on the filesystem (`/run/*.sock`) are not network interfaces and
  stay reachable, except the system ones confinement masks.
- **No terminal, descriptor or keyring of Reanimator's.** Every check starts
  in a session of its own with no input and no inherited descriptors (and on
  Linux its own session keyring), so it cannot type into or write to the
  terminal you ran Reanimator from. Whatever it leaves running in its group
  is ended when it exits.
- **Confinement** (ADR-010). On Linux with unprivileged user namespaces, run
  as an ordinary user (never root), each check runs in its own namespaces:
  - the system is read-only and its disposable copy is the only place a
    write lands;
  - `$HOME` is hidden, with the Ruby, gem and Bundler directories under it
    kept read-only and credential files in them masked;
  - the copy stands at the checkout's own path, so the original is out of
    reach and what records that path still works;
  - the Bundler and RubyGems files Reanimator can locate (config files,
    cached git sources, gemrc) keep their settings and lose their
    credentials;
  - `/tmp` is private;
  - it gets no terminal and no capabilities, and no process outlives it.

  On an Apple-silicon Mac with macOS 26 or later and Apple's
  [`container`](https://github.com/apple/container) 1.8.0 or later running,
  each check instead runs in a Linux arm64 VM of its own, from the official
  `ruby` image for the contract's Ruby floor, pinned by digest in
  Reanimator. The floor has to be 3.2, 3.3, 3.4 or 4.0: for any other, such as
  `>= 3.1`, there is no image, and nothing is confined. Only its disposable copy is shared, the root is read-only, it
  runs as your uid with no capabilities and no terminal, and its VM is gone
  when it ends. Its result says it ran on Linux, not on macOS. Reanimator
  never installs `container`, starts it or pulls the image: it tells you the
  `container image pull` to run. A check that runs through the bundle is not
  confined yet (installing gems is a later step), and is not run, unless you
  allowed an unconfined run (below) under `balanced` or `custom`. The VM is not
  your Mac, so a check that fails there says so, and with that permission it
  runs once more on your Mac, whose result stands.

  A probe proves each property on the host before any check is trusted to
  it. Where it is not proven, no check runs. Under `balanced` and `custom`
  you can allow it for one run, before the command
  (`reanimator --allow-unconfined baseline --execute`); `strict` and `local`
  require confinement whatever you pass. An unconfined check
  can read your home directory and Reanimator's own environment, write
  outside its copy and signal your processes, and the `Mode:` line says so.
- **Environment.** Every check is *given* an allowlist of variables (`PATH`,
  `HOME`, locale, `CI`, the Ruby and Bundler settings that choose a
  toolchain) and no tokens.
- **Limits, per process.** 30 minutes of CPU, 4 GiB of address space and 1024
  open files per process (memory on Linux only). When confined, a check also
  gets 512 processes and one shared 4 GiB of scratch space (on a Mac half of its memory for
  `/tmp`, an eighth each for `/var/tmp` and home). Memory across a
  check's processes, a tmpfs it mounts in a user namespace of its own, and
  disk in its workspace are not limited, except that confined on a Mac the
  check's whole VM, scratch space included, has 4 GiB of memory and 4 CPUs. A check that
  is seen to run into a limit is an *error* - unproven - naming the limit, not a
  failure of the code.

Where a requirement cannot be met, Reanimator refuses to execute rather than
running unprotected:

```console
$ reanimator baseline --execute   # strict posture, on a Mac without the image
State:   UNPROVEN — A claim exists but sufficient executable evidence is absent or stale.
Mode:    not executed — the strict posture requires denied network egress and this runner cannot enforce it (no network sandbox on arm64-darwin23); and the strict posture requires checks confined to their workspace and this runner cannot prove it (the pinned image for Ruby 3.3 is not present; pull it with `container image pull docker.io/library/ruby@sha256:b4412f52b305201f13b9e4b7c6b3596b9cdc8c86de7c5ded37baa4af80ac2da9`)
```

Once the image is present and the probe passes, the same Mac runs `strict`
confined, with the VM's network denial standing in for the namespace:

```console
Mode:    executed (bounded, read-only; network egress denied: each check's VM has no network but loopback (--network none); confined to its workspace in Apple container, proven on this host: each check ran on Linux arm64 in a virtual machine of its own (ruby:3.3, docker.io/library/ruby@sha256:b4412f52b305201f13b9e4b7c6b3596b9cdc8c86de7c5ded37baa4af80ac2da9), not on macOS; only its copy shared, read-only system, private /tmp, nothing of your home, of Reanimator's environment only allowlisted settings, no capabilities, no terminal, no process outlives its check, and its VM is torn down within about 2s of Reanimator being killed outright; limits per check (its VM) 4 CPUs, 4096 MiB of memory for its processes and its /tmp (half of it at most), /var/tmp and home (an eighth each) together, 512 processes; per process 1800s CPU, 1024 open files; not limited: disk in the workspace, and in the log `container` keeps of its output while it runs)
```

On a Mac without a proven Apple `container`, and for a check that needs the
bundle, nothing executes until you allow it, for that run, and the report then
says what the checks could reach. Do that only for code you would run yourself:

```console
$ reanimator baseline --execute                      # balanced posture, on macOS
Mode:    not executed — this runner cannot prove that checks are confined to their workspace (Apple's `container` is not installed (not found in a root-owned system directory: …)); reanimator --allow-unconfined COMMAND runs them anyway: checks then run as you, able to read your home directory and Reanimator's own environment, write outside their copy, signal your processes, and leave running a process that left their session or outlived a Reanimator killed outright

$ reanimator --allow-unconfined baseline --execute
Mode:    executed (bounded, read-only; network not restricted; the balanced posture's package-registry allowlist is advisory; not confined (Apple's `container` is not installed (not found in a root-owned system directory: …)): checks ran as you, able to read your home directory and Reanimator's own environment, write outside their copy, signal your processes, and leave running a process that left their session or outlived a Reanimator killed outright; limits per process 1800s CPU, 1024 open files; no memory (address space) or process count limit here; not limited: memory across processes, disk in the workspace)
```

Other formats: `--format check` (the GitHub Check surface) and `--format json`,
whose `confinement` is `confined` only when every check that ran was (else
`partial`, `unconfined`, `refused`, or `none` when nothing ran).

#### In CI — exit status and annotations

The exit status separates the tool from the repository, so CI goes red only
when a human is actually needed:

| Exit | Meaning |
| --- | --- |
| 0 | Nothing needs a human. |
| 1 | Reanimator could not do its job (bad input, an unreadable path or contract), or `drift` needs review. |
| 2 | A human is needed: a required criterion failed, lacks evidence or errored (checks asked to execute that could not run count too), a family edge broke or, asked to execute, was not proven, or a `repair` produced anything but a healthy no-op — a verified draft waiting for a human counts. Criteria Reanimator cannot establish yet, such as a web app's boot smoke, keep the state Unproven without failing the run. |

Inside GitHub Actions the same findings also surface without anyone opening the
log: each blocking finding becomes an `::error` annotation, each advisory
criterion with a real problem a `::notice`, and the check surface is appended to
the job summary. One annotation per finding, per run. Reports quote text the
repository controls, so they are printed between `::stop-commands::` markers and
cannot forge or silence an annotation. `--format json` stays pure JSON, and
`contract --export` YAML, written so that the runner finds no command in it.

```yaml
# Ubuntu runners restrict the user namespaces that confine a check, and
# without them no check runs. Prefer this to --allow-unconfined.
- run: sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
- run: bundle exec reanimator baseline --execute --format check
```

Advisory criteria never fail the job. To make one blocking — say, declared Ruby
support that CI no longer exercises — declare it required:

```yaml
# .reanimator.yml
acceptance:
  checks:
    - id: support_matrix
      claim: "Declared Ruby versions are exercised."
      evaluator: support_matrix
      required: true
```

### 5. Prove an agent is ready — `agents` and `commission`

The agent is a replaceable life-force adapter: a repair provider is *commissioned*
against a disposable fixture and graded independently — **without any repository
write**.

```console
$ reanimator agents
Coding agents:
  ✓ local (available) [plan, patch, repository_edit, sandbox_exec]
  ◦ codex (unavailable) [...] — No credentials found (set OPENAI_ACCESS_TOKEN); connect the codex provider first.

$ reanimator commission
Commissioning — local
Readiness: READY
Capabilities: plan, patch, repository_edit, sandbox_exec
Mode: executed (bounded, read-only; …; confined to its workspace by Linux namespaces, proven on this host; …)
Objective: arithmetic (at risk → alive)
Cost: $0.00  Latency: 0.001s  Tools: repository_edit, patch  Network: none
A connected profile is proven ready. NO REPOSITORY WRITES WERE REQUIRED.
```

The agent proposes a **patch as data**; the harness applies it to a separate,
clean copy and grades it with Reanimator's own evaluators. Where checks cannot be
confined, `commission` and `repair` need `--allow-unconfined` too. A patch that reaches
for a protected or verifier path is refused — the anti-gaming rule, enforced.

### 6. Bounded repair — `repair`

A repair is found, applied in an isolated workspace, and **re-verified
independently** before anything is proposed. The result is a *draft PR
artifact* — never a write, never a submission.

```console
$ reanimator repair            # on a healthy repo
Outcome:  NO-OP (nothing to repair)

$ reanimator repair            # repair not yet enabled in the contract
Outcome:  ESCALATION
Reason:   Repair is not enabled for patch_dependency (max autonomy diagnose); enable repair to proceed.

$ reanimator repair            # repair enabled, a fixable failure present
Outcome:  DRAFT PR (proposed, not submitted)
Evidence: at_risk → alive
Proposed draft PR:
  branch: reanimator/repair-arithmetic-901cec8a
  title:  Fix: add(2, 2) equals 4.
NO SOURCE WAS WRITTEN TO THE REPOSITORY.
```

Every outcome is recorded as an immutable run-ledger entry (`no_op`, `report`,
`draft_pr`, `escalation`, `safe_stop`). Submitting a proposed change to GitHub is
a deliberate, separate step — not something repair does on its own.

### Repository families — `families` and `gates`

Related projects are a compatibility graph, not isolated targets. Families are
inferred from portfolio structure (a project and its `-examples` suite,
`-example-*` deployment samples, `-docs`, or a `<host>-<project>` plugin):

```console
$ reanimator families ~/src/*
Repository families — 2 families (4 repositories that must stay alive together)

Family: agentic
  - agentic (library)
  - agentic-examples (compatibility suite)
  edge: agentic -> agentic-examples (compatibility suite)
  gate: agentic requires its own proof command in agentic-examples
```

`gates` proves each edge by running the downstream member's own check — read-only,
bounded, in a disposable copy, so an upstream change triggers downstream checks
**without opening anything downstream**. A failure names the exact edge:

```console
$ reanimator gates ~/src/* --execute
Family gates — slimer
Mode: executed (bounded, read-only; network not restricted; …; confined to its workspace by Linux namespaces, …)
  ✗ slimer -> slimer-example-docker (deployment example) — bin/smoke failed.
BROKEN EDGE: slimer -> slimer-example-docker (deployment example)
```

A repository can also declare its membership (`family: {id:, role:}`), and a full
section 10 family policy with explicit `members:` and `gates:` is parsed as-is.
Declaration always wins over inference.

### Configuration drift — `drift`

A contract is only trustworthy while it still describes the repository. Drift
detection compares what a repository resolved to when you recorded it against
what its evidence resolves to now, and sorts every difference by one question:
**is less being proven than before?**

```console
$ reanimator drift                       # what am I required to prove right now?
Contract snapshot — codenamev/widget
Intent:   maintain   Profile: ruby-gem   Security: balanced posture
Proves:   4 criteria (2 required)
Evidence: runtimes 3.3, 3.4 · security gates dependabot

Nothing was written. Record this with `reanimator drift --record` so later drift has something to be measured against.

$ reanimator drift --record
Recorded contract snapshot for codenamev/widget → .reanimator-snapshot.json

$ reanimator drift                       # now there is something to compare against
Configuration drift — codenamev/widget

Policy changes (review required) — 3
  ! supported runtime removed: 3.2
    The runtime matrix narrowed: a version that used to be exercised no longer is.
  ! security control removed: dependabot
    A security gate was removed; it is no longer part of the proof.
  ! criterion tests command: bundle exec rspec → bin/rspec
    A required obligation is proven by another command, which may prove less; only a person can say.

REVIEW REQUIRED: 3 policy changes — less may be proven than before.

Intended? Re-record with: reanimator drift --record
```

A narrowed matrix or a removed gate is a policy change nobody necessarily
decided on, so it is never buried in the benign list. Neither is a required
check that runs another command: `bin/rspec` may prove as much as before and
`true` proves nothing, and Reanimator cannot tell which it is (ADR-014). The command
exits non-zero on policy drift, so CI can gate on it (and says how to accept
drift you meant). The snapshot captures
*discovered* evidence too — drift that never touches `.reanimator.yml` is
still caught.

The snapshot lives **in the repository**, committed as
`.reanimator-snapshot.json` beside `.reanimator.yml`. That is deliberate:
the contract and the record of what it last required are the same kind of
thing, and keeping both under review means a policy change arrives as a diff in
a pull request rather than as state hidden inside a tool.

#### Across a portfolio

Pass several paths and drift becomes a triage list. Each repository is compared
against its own snapshot, and one unreadable member never stops the rest:

```console
$ reanimator drift ~/src/*
REANIMATOR DRIFT
Portfolio: portfolio
Mode: read-only

REVIEW REQUIRED — 1 repository
  - codenamev/widget
    1 policy change
      ! security control removed: dependabot
        A security gate was removed; it is no longer part of the proof.

CHANGED, BENIGN — 1 repository
  - codenamev/doodad
    · criterion lint command: bundle exec rubocop → bundle exec standardrb

UNCHANGED — 3 repositories
  - codenamev/gadget
  - codenamev/gizmo
  - codenamev/thing

NOT RECORDED — 1 repository
  - codenamev/fresh
    nothing to compare against yet

REVIEW REQUIRED: 1 policy change across 1 repository — less may be proven than before.
Intended? Re-record with: reanimator drift --record

NO FILES WERE WRITTEN. NO SOURCE CHANGES WERE MADE.
```

For repositories you cannot commit a file into, `--snapshots DIR` keeps them
side by side keyed by repository instead:

```console
$ reanimator drift ~/src/* --snapshots ~/.reanimator/snapshots --record
```

Three outcomes are deliberately distinct. A repository with **nothing
recorded** is named, not counted as fine, and does not fail the gate — a first
run has nothing to compare against. A repository whose snapshot **cannot be
read** does fail it: "we could not tell" is not "nothing changed", and
corrupting a snapshot must never be a way to pass. Benign change never fails
it at all.

### Security posture — what it actually binds

The posture is a named decision with consequences, not a label. It decides how
much security evidence a repository has to show; the project's shape does not.

```yaml
# .reanimator.yml
version: 1
intent: maintain
profile: ruby-gem
security:
  posture: strict      # strict | balanced | local | custom
```

| Posture | Blocks without evidence | Reported, not blocking |
| --- | --- | --- |
| `strict` (default for private repositories) | security policy, dependency review, secret scanning | static analysis, ownership |
| `balanced` (default for public repositories) | — | dependency review, secret scanning, security policy |
| `local` | secret scanning | dependency review |
| `custom` | — | — |

Controls are named by **obligation, not by tool**: "dependency risk is reviewed"
is satisfied by Dependabot, `bundler-audit`, or `actions/dependency-review-action`
alike, so a repository that already solved the problem its own way is credited
rather than asked to adopt ours. A control with no evidence is reported as
*missing evidence* with the remedy attached — never as a silent pass:

```console
  •  security-secret-scanning: Committed secrets are scanned for.
     — No secret scanning found. Add gitleaks or trufflehog to CI.
  ✓  security-policy: A security policy says how to report a vulnerability.
     — A security policy is published (SECURITY.md).
```

Under `strict` and `local` those gaps are blocking, so a repository with no
security evidence is **Unproven**, not Alive. When the gap is a deliberate,
tracked decision, accept it with a waiver rather than weakening the posture.

`custom` implies nothing in either direction: "no hidden relaxation from a
preset" means Reanimator adds no control you did not ask for, either.

What executed checks may see and use can be tightened, never loosened:

```yaml
security:
  posture: balanced
  secrets:
    paths: ["~/.aws", /etc/deploy-keys]   # hidden from checks, on top of $HOME
    env: [AWS_PROFILE]                     # dropped from the allowlist
  limits:                                  # per process (processes: per check); lower freely, raise up to the cap
    cpu_seconds: 1800                      # cap 7200
    memory_mb: 4096                        # cap 16384
    processes: 512                         # cap 4096
    open_files: 1024                       # cap 65536
```

Only confinement keeps a declared secret: a path can only be hidden by it,
and an unconfined check could read a dropped variable from Reanimator's own
environment. So declaring either makes confinement required under every
posture; where it cannot be proven, nothing runs. Limits are per process (the
process count per check). A limit above its cap is cut to the cap, with a
note. Removing a secret or raising a limit is policy drift.

### Accepted risk — waivers

Sometimes a known failure is a deliberate, tracked decision, not a gap. A waiver
records it as **accepted risk** — visible, attributable, and kept out of the
vitality rate — without pretending it passed:

```yaml
# .reanimator.yml
version: 1
intent: maintain
profile: rails-app
waivers:
  - target: boot                       # the acceptance-criterion id
    reason: "needs a running service; tracked in OPS-7"
    expires: 2030-01-01                # optional; past this it fails closed
```

The baseline then reports `boot` under "Accepted risk (waived)" instead of as a
blocker, and the repository can be **Alive** with the risk shown separately, as
long as another required check that runs the code - here its tests - still
passes (ADR-013). An
expired waiver stops applying and the obligation is blocking again.

### Resolved autonomy — `permissions`

```console
$ reanimator permissions
Permissions — codenamev/widget (autonomy: observe=automatic diagnose=automatic repair=disabled …)
  Patch dependency update: max=diagnose | observe=auto diagnose=auto repair=off submit=off merge=off …
  CI or verifier modification: max=diagnose | … [elevated review]
```

Task-class defaults (section 11) are intersected with the repository's *enabled*
autonomy and the safety floor: with repair/submit opt-in and off, everything
clamps to diagnose; merge is always off in v1.

### The portfolio baseline (Appendix A)

```console
$ reanimator portfolio ~/src/* --name codenamev
REANIMATOR BASELINE
Portfolio: codenamev
Mode: read-only (planned)

ALIVE
  - agentic
UNPROVEN
  - ups
    - Boot smoke against /up needs a running service; not established in a read-only baseline.

NO SOURCE CHANGES WERE MADE
No coding agent was required.
```

## Library API

The CLI is a thin shell over a plain Ruby API — the same "80% path" in one call:

```ruby
require "reanimator"

Reanimator.inventory(paths)          #=> Reanimator::Portfolio
Reanimator.discover(path)            #=> Reanimator::DiscoveryResult
Reanimator.contract(path)            #=> Reanimator::EffectiveContract
Reanimator.baseline(path, execute: true) #=> Reanimator::Baseline
Reanimator.snapshot(path)            #=> Reanimator::ContractSnapshot
Reanimator.drift(path, since: file)  #=> Reanimator::DriftReport
Reanimator.portfolio_drift(paths)    #=> Reanimator::PortfolioDrift

baseline = Reanimator.baseline(".")
baseline.state.to_sym                  #=> :unproven
baseline.verified_vitality_rate        #=> 0.0
baseline.to_h                          # fully serializable
```

## Core model

The nouns that stay stable while implementations evolve (spec section 02):

| Concept | Class |
| --- | --- |
| Lifecycle intent | `LifecycleIntent` (maintain, monitor, preserve, incubate, retire, upstream, ignore) |
| Vitality profile | `VitalityProfile` / `Profiles` (ruby-gem, ruby-cli, rails-app, rails-legacy, …) |
| Discovered fact | `DiscoveredFact` (+ `Provenance`, `Confidence`) |
| Effective contract | `EffectiveContract` (+ `EffectivePolicyResolver`, `SafetyFloor`) |
| Baseline | `Baseline` (+ `BaselineRunner`, `Evaluators`, `ProofOfLife`) |
| Repository state | `RepositoryState` (alive, at risk, needs you, recovering, unproven, sleeping, diverged, retired) |

Two rules are **enforced**, not just documented:

- An owner-declared contract wins over inference.
- Neither a declaration nor discovery may loosen the safety floor — merge stays
  off in v1, verifier and contract paths stay protected, and a task that
  modifies the rules of proof cannot use them to approve itself.

## Specification coverage

| Spec area | Status |
| --- | --- |
| 01–02 Model, goals, constraints | ✅ Implemented |
| 04–05 Portfolio intake, lifecycle intent | ✅ `Portfolio`, `Classifier`, `Cohort` |
| 06 Discovery by confirmation & drift | ✅ `Detectors::*`, provenance, confidence, `DriftDetector`, `PortfolioDrift` |
| 07 Configuration & precedence | ✅ `EffectivePolicyResolver`, `SafetyFloor` |
| 09 Acceptance criteria, verifier isolation & waivers | ✅ `AcceptanceCriterion`, `Evaluators`, `Waiver` (accepted risk) |
| 14–15 Baseline & proof-of-life | ✅ `BaselineRunner`, `ProofOfLife`, `Reports` |
| 08 Agent connections, commissioning, routing | ✅ `Agents::*`, `Commissioning`, `Routing::Router` |
| 11 Autonomy ladder & permission model | ✅ `AutonomyLevel`, `TaskClass`, `PermissionModel` |
| 13 / 17 Bounded repair & run ledger | ✅ `RepairRun`, `Obligation`, `ProposedChange`, `Run` (no writes) |
| 18 MVP slices 1–4 | ✅ Inventory→baseline→commissioning→bounded repair |
| 10 Repository families & compatibility graphs | ✅ `Relationship`, `Family`, `FamilyInference`, `Family::GateRunner` |
| 12 Security controls | ✅ `SecurityControl`, `SecurityPosture#obligations`, `Evaluators::SecurityEvidence`, `EgressControl` (denied egress enforced on Linux and in the Mac's VM, refused elsewhere, filesystem Unix sockets not covered; the balanced registry allowlist is advisory), `Confinement` (checks confined to their workspace on Linux as an ordinary user, proven by probe; required by `strict`/`local` and by declared secrets, under `balanced` where it can be proven, and otherwise only with `--allow-unconfined`; checks run in a copy in the checkout's place, located Bundler/RubyGems credentials left out; no terminal for any check; per-process limits; on an Apple-silicon Mac in a VM of its own through Apple `container`; cgroup memory/disk limits on Linux not yet), `CheckEnvironment`, `ResourceLimits` |
| 16 Escalation delivery | ✅ Exit status 2, `Reports::Annotations`, `ActionsSurface` (annotations + job summary); `SupportMatrix` catches narrowed support |
| Draft-PR *submission* to GitHub | ⏸ Paused, not built: it waited for confinement (ADR-010), which 0.4.0 ships, and will require a proven-confined `repair --propose` |
| GitHub App, web UI | ⏳ Explicitly later (spec sections 03, 18) |

See [`.architecture/decisions`](.architecture/decisions) for the reasoning
behind key choices.

## Development

```console
$ bin/setup          # install dependencies
$ bundle exec rake   # run specs and StandardRB
$ bin/console        # an IRB session with the gem loaded
```

Releases are manual and credential-free — see [RELEASING.md](RELEASING.md).

## License

Released under the [MIT License](LICENSE.txt).
