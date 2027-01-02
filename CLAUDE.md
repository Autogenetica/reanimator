# Reanimator

Turn repository intent into a verified, low-friction stewardship contract.

**North star:** the first successful run proves something useful *without
changing a single line of code*. Read-only first, and read-only by default.

## How to work in this repo

- **Refactor after every commit.** Follow each behaviour change with a separate
  refactoring commit (Fowler's two hats), so the next change is easier to make.
  A refactoring commit must change **no spec** — the untouched suite is the
  proof that behaviour was preserved. When the change is a rename, say so
  plainly rather than pretending nothing moved.
- **Verify by running, not by asserting.** A green suite is necessary and not
  sufficient. Before claiming a slice works, run the CLI against a real fixture
  repository and read what it actually printed. Most bugs found here surfaced
  that way and not in RSpec.
- **Fail closed.** "We could not tell" is never proof. An unreadable snapshot,
  an expired waiver, an evaluator that errored, a corrupt input — each must
  block rather than pass quietly. Several real defects here were exactly this
  shape, so treat any new "we'll skip it if we can't read it" path as suspect.
- **Credit evidence that already exists.** Criteria and security controls are
  named by *obligation*, not by tool: Dependabot, `bundler-audit` and
  `actions/dependency-review-action` all satisfy "dependency risk is reviewed".
  Never ask a repository to re-declare something it has already proven.
- **The safety floor is not negotiable.** No layer may loosen verifier
  isolation, remove a protected path, or enable automatic merge in v1. If a
  feature needs to bend it, that is an ADR, not a patch.
- Design decisions live in `.architecture/decisions/`. Write an ADR when you
  make one; `ADR-006` is the model for recording rejected alternatives too,
  which is usually the more useful half.
- Commit messages explain **why** in prose, not what the diff already shows.

### Reviewing changes

Every pull request gets fresh adversarial reviewers, one round at a time,
until one returns MERGE; see `.architecture/review/README.md` for the
process, `lenses.md` for briefs, and the catalogues of attack classes.
Write the threat model into the brief first, never show a reviewer an
earlier round's answers, and turn each confirmed finding into a catalogue
class. `script/review/linux` and `script/review/mutate` are the harnesses.
These tools and `bin/ci` are trusted only as origin/main's copies, since a
pull request can edit its own: they run main's copy when theirs differs,
`--self` is for developing them, and for an untrusted change start main's
copy yourself, from a directory outside the checkout (the README's "Trust
the tools only from main").

## Agent safety

Agents here run repository code on purpose, so the process limit that keeps
them from taking the machine down is enforced, not advised: start Claude with
`claude-safe` (installed by `script/safety/setup`) at the root of a checkout of
main, and the committed `.claude/settings.json` hook refuses risky work in a
session that was not started with it. A branch cut before PR #37 has no hook
until main is merged into it. The rest are rules to follow:
hostile fixtures run only in the lab account, a capped container or a remote
agent; at most one Docker- or VM-heavy agent at a time. See
`.architecture/review/SAFETY.md`.

## Commands

```bash
bin/setup                                       # bundle install
bundle exec rake                                # specs + StandardRB (expect 1528 examples, 45 pending on a Mac with Apple container and alpine:latest, 76 without; 1519, 34 pending on Linux as an ordinary user, 31 of them Apple container's)
bundle exec exe/reanimator baseline . --execute  # prove this repo on itself (on a Mac its bundle checks need --allow-unconfined)
bundle exec exe/reanimator contract .            # resolved contract, incl. security posture
bundle exec exe/reanimator drift .               # compare with the committed snapshot (CI does)
bundle exec exe/reanimator drift . --record      # re-record after an intended contract change
bin/ci                                          # main.yml's jobs in Docker, against HEAD
```

Hosted CI (`main.yml`) gates pull requests. **`bin/ci`** runs the same jobs
locally in Docker, for when hosted runs are unavailable or to check before
pushing: it tests HEAD merged into a freshly fetched `origin/main`, like a
`pull_request` run, works from a worktree, and its last line names the
commits tested - quote it in the PR when it stands in for hosted CI. It runs
the Ruby 3.3/3.4 matrix as an unprivileged Linux user with user namespaces
allowed, self-stewardship and drift, and TruffleHog over the whole history.
The specs of `reanimate` that need a real container are pending without Docker, `ruby:3.4`, `node:24` and `rust:1` already present, as in `bin/ci` (10 more there, and the one for `rust:1` in hosted CI).
On Linux the pending specs are the case-insensitive filesystem one, the root one, and the Apple container ones, which need a Mac with `container` running and `alpine:latest` already present (they never pull).

Ruby >= 3.3.0. CI exercises 3.3 and 3.4.

## State

0.4.0 is published to RubyGems via trusted publishing (no stored API key); see
`RELEASING.md` for the cut checklist. It is the first release that confines
executed checks. 0.2.0 was cut but never published; its changes first shipped
in 0.3.0. The README's specification-coverage table
is the authoritative map of what is implemented. Two files still say
"Frankenstein" on purpose: `ADR-006`, which records the rename, and the
changelog note explaining it.

This repository stewards itself: the `stewardship` CI job runs
`baseline . --execute` and `drift .` against the committed
`.reanimator-snapshot.json`. A policy change to the contract fails CI until the
snapshot is re-recorded in the same pull request: a changed intent, profile or
posture, widened autonomy, an unprotected path, a narrowed Ruby matrix, a
removed security control, a dropped or relaxed required criterion, a moved
evaluator, a required criterion that runs another command, a criterion whose command disappeared, a waiver added, extended,
or given an expiry that cannot be read, a secret path or environment name no
longer hidden from executed checks, or a raised resource limit. A lost command counts even on an optional
check, while dropping that check is benign: a criterion that stays but proves
nothing is a silent hole, where a removed one is a visible decision. Benign
changes — another command for an optional check, narrowed autonomy, a dropped optional check, a
wider matrix, a newly hidden secret, a lowered limit — only show in the drift report, so re-record after those too, or
the snapshot goes stale. Drift recognises one repository across transports only
on github.com, gitlab.com and bitbucket.org; other remotes must match exactly.
The drift step is skipped in forks, whose origin is a different repository.

## What is deliberately not built yet

Each of these was stopped on purpose, not forgotten.

1. **The `submit` rung (§11) — paused.** A design
   was built and reviewed adversarially twice (PR #14, kept open as a draft):
   token from `REANIMATOR_GITHUB_TOKEN`, opt-in by contract and run, split into
   `repair --propose` and `submit`. Both reviews showed that while executed
   checks run as the invoking user, repository code can outlive its command,
   read a later process's token, or rewrite the proposal `submit` trusts.
   Separate processes are not a boundary without user and filesystem
   isolation. Confinement has since shipped, in 0.4.0 (ADR-010), but `submit`
   has not been taken up again; when it is, it will require a
   `repair --propose` run that was *proven* confined (decision 5). `reanimate`
   opens pull requests too, but only on an answer to what it has shown
   (ADR-015); that is not the `submit` rung.
2. **The rest of §12 isolation.** Denied egress is enforced or refused
   (`EgressControl`, ADR-007), and on Linux executed checks are confined to
   their workspace, given an environment allowlist and held to resource
   limits (`Confinement`, `ExecutionBoundary`, ADR-010), each proven by probe.
   On an Apple-silicon Mac (macOS 26+, `container` 1.8.0+ running, the
   pinned `ruby` image pulled by the user) each check runs in a Linux VM of
   its own (`Confinement::AppleContainer`), except checks that run through
   the bundle: not built is the confined gem-install prepare step, so those
   are errors, or with `--allow-unconfined` under `balanced` run unconfined
   and named. `balanced`'s package-registry allowlist
   is advisory and the report says so. Do not let `SECURITY.md` or the README
   claim more.
3. **Platform work (§03, §18).** GitHub App, web UI, scheduled/continuous runs.
