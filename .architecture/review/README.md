# Adversarial review

Every pull request here is reviewed adversarially before it merges, and the
reviews find real fail-open defects that a green suite missed. This
directory makes the process repeatable: how a round is run, how a reviewer
is briefed, and the catalogues of attack classes earlier rounds found.

- [`lenses.md`](lenses.md): briefs to copy, with placeholders.
- [`catalogue-confinement.md`](catalogue-confinement.md): executed-check
  confinement, egress and the safety floor.
- [`catalogue-contract.md`](catalogue-contract.md): reading `.reanimator.yml`.
- [`catalogue-reanimate.md`](catalogue-reanimate.md): the `reanimate` command.
- [`catalogue-tooling.md`](catalogue-tooling.md): `bin/ci` and the review
  harnesses, which judge a tree that wants to pass.
- `script/review/linux`: a throwaway Linux container with an unprivileged
  user, planted fake secrets, no network and a gem cache of its own.
- `script/review/mutate`: applies one-line mutations to a copy and reports
  which ones the suite notices (killed, survived, timeout, error, or did
  not apply).

## The process

**Default: one structured reviewer per round.** Brief one fresh reviewer
from `lenses.md` to make three passes in order:

1. **Channel sweep.** List every surface the change touches, and every
   channel through which a hostile input or process could reach something
   it should not (files, descriptors, devices, sockets, `/proc`, signals,
   terminals, environment, the report). Test each one, not a sample.
2. **Inputs as attacker.** Treat every input as hostile: every contract
   field the change reads, every environment variable Reanimator starts
   with, and how Reanimator itself is started, interrupted and killed.
3. **Regression.** Walk the catalogue for the area and test each class
   against this change.

Then look beyond the catalogue. A catalogue records what earlier rounds
found; a reviewer who stops at it only finds old bugs.

**Security-critical pull requests** (confinement, egress, the safety floor,
the `submit` rung): round 1 is a team of three reviewers, one lens each: the
channel sweep; inputs as attacker, including the contract; and process
lifetime, limits and the truthfulness of the docs. None sees another's
findings. They run one after another whenever they use Docker or a VM, which
for these pull requests is nearly always (see "Keep the machine up").
Later rounds go back to one structured reviewer each, until one returns
MERGE.

**The merge gate is unchanged.** A fresh reviewer each round, never one who
saw an earlier round's conclusions. Merge only when a reviewer returns
MERGE, its should-fix items are done, and CI is green (hosted, or `bin/ci`
locally and quoted in the pull request). Fixes are verified by running the
CLI and by mutation, not only by the suite.

## Trust the tools only from main

`bin/ci`, `script/review/linux` and `script/review/mutate` decide whether a
change passes, so they cannot be copies the change under review wrote:
a pull request that edits them could make itself pass. Each one compares
itself with origin/main's copy and, when they differ, runs origin/main's
instead and says so; `--self` runs the checkout's own copy, for developing
the tool, and labels the run untrusted. That catches an edit to the tool,
but not a pull request that removes the check itself, so for a change you
do not trust, start main's copy rather than the checkout's:

```bash
# from the checkout under test; the copy goes outside it, never into tmp/,
# where the change under test controls every path. The ref is given in full:
# a fork's tag named origin/main would win over the short name
(d="$(mktemp -d)" && trap 'rm -rf "$d"' EXIT && git fetch -q origin +refs/heads/main:refs/remotes/origin/main && git --no-replace-objects show refs/remotes/origin/main:bin/ci >"$d/ci" && bash "$d/ci")
```

and run `script/review/linux` and `script/review/mutate` from a checkout of
main, with `--src` pointing at the tree under review: both take the
trusted copy and the gem seed from that checkout's origin/main, never from
`--src`'s, which a fork chooses. The gem seeds are built only from
origin/main, keyed by its commit and the UTC day, and mounted read-only.

Neither tool gives the tree under review the network. `bin/ci` installs a
job's gems offline from the seed and runs the job with `--network none`.
If that install fails, for any reason, the job fails and says why (naming
a gem the seed lacks); it is never retried with the network. Only
`bin/ci --online-install` lets the install step fetch gems, and then the
tree's Gemfile and gemspec can reach this machine's services while they
install, which the run's last line says. `bin/ci`'s secret scan keeps the
network, since TruffleHog verifies a candidate secret by trying it; it runs
none of the tree. `script/review/linux` is offline the same way (see its
header for `--online-setup` and `--network`).

Hosted CI is not the same in two ways: its runner has the network
throughout, but no maintainer's services behind it; and it resolves gems
fresh on every run (Gemfile.lock is not committed), where `bin/ci` uses
the day's seed, so a gem released since then reaches hosted CI first.

## What the tools guard against

The tree under test, and the fork it comes from, are hostile. They must not
be able to pass a run that should fail, run anything on the maintainer's
machine, read the maintainer's files, credentials or other branches, reach a
network they were not given, or change what a later run does. The person
running the tools is honest and makes mistakes, which must fail closed or be
announced.

These are limits, recorded so that a review does not have to find them again:

- **The kernel is shared.** The tree gets a container, not a machine of its
  own. A kernel exploit is out of scope, and so is a channel between two
  containers that run at the same time and both want it.
- **A tree decides what its own suite says.** It can skip its specs, exit 0
  from its Gemfile, or fail on purpose because the text changed. The tools
  keep it from forging *their* verdict; reading the diff is what catches the
  rest, here as on hosted CI.
- **Starting the pull request's own copy of a tool runs the pull request.**
  So does `--self`, and so does `mutate` without `--linux`.
- **The secret scan has the network, and the tree can aim it.** TruffleHog
  tries a candidate secret against the host written beside it, so a committed
  string can make it contact any address, a service on the maintainer's own
  machine included, with credentials the tree chose. It runs none of the
  tree, and has nothing of the maintainer's to send.
- **Container disk is not limited**, and neither is what `script/review/linux`
  prints: it passes COMMAND's output through as it is.
- **`--root`, `--network` and `--online-setup` give the tree what they say.**
- **A variable set on purpose to defeat a tool will.** A leftover one is a
  mistake, and is handled.

## Keep the machine up

A reviewer of PR #34 took the owner's Mac down with a fork bomb it had
written to test confinement; [`SAFETY.md`](SAFETY.md) has the story, the
enforced limits and the rules. For a review they come to this:

- At most one agent using Docker or a VM at a time, and two agents in all.
- `bin/ci` and `script/review/linux` cap every container they start
  (processes, memory, CPUs). Neither limits disk, so a hostile payload that
  fills it needs a bound of its own. A container started any other way needs the
  same caps.
- A payload meant to do damage starts with
  `[ -e /etc/reanimator-review-sandbox ] || exit 99`. Only
  `script/review/linux` creates that file, so a check that was meant to be
  confined but ends up running on the host does nothing. In another capped
  container, create the file yourself; never on a machine, the lab account's
  included, since every account on it would then pass.
- Exit 99 means the payload did not run. It proves nothing, so never report
  it as "held".
- A fork that fails, or a process count or load far above normal, ends the
  review at once.

## Why this shape

On 2026-12-18 the round-1 commit of PR #33 (`5888ec1`, Linux confinement)
was reviewed again by fresh reviewers under different briefs, and graded
against the 21 items rounds 1 to 3 of that pull request had found, 8 of them
blocking:

| Arm | Blocking found | All valid found | Beyond the 21 | False positives | Wall time | Tokens (approx.) |
|---|---|---|---|---|---|---|
| Original rounds 1 to 3 | 8/8 | 21/21 | - | - | hours, three rounds with fixes between | - |
| A: the original round-1 brief | 3/8 | 5/21 | 1 | 0 | 8.4 min | - |
| B: one structured reviewer, three passes and a checklist | 8/8 | 13/21 | 1 | 0 | 7.7 min | ~133k |
| C: three parallel lenses (union) | 7/8 | 16/21 | 1 | 0 | 7.2 min | ~339k |
| B and C together | 8/8 | 17/21 | 2 | 0 | - | - |

Read it with its limits in view:

- **It is one pull request.** One area, one commit, one grader.
- **B and C are upper bounds.** B's checklist and C's lens briefs were
  written after their author had seen the answers, so they are steered
  towards them. A, the brief round 1 actually used, is the only clean arm,
  and it found 3 of 8 blocking items, about what round 1 found then (4).
- **What it does show:** a structured brief roughly tripled what a single
  first round found, at the same wall time, with no false positives. Three
  lenses found more items in total (16 against 13) at about two and a half
  times the tokens, and missed one blocking item the single reviewer found
  (a withheld variable read from the parent's environment). Every arm found
  something none of the original rounds had.
- **Never found by any arm:** a stale doc line, a crash on a field that did
  not exist yet at that commit, `PATH` directories under the home, and two
  misleading messages. All docs or nits; the truthfulness lens exists
  because docs are what reviewers skip.

So the default is the cheaper arm that found every blocking item, and the
team is kept for the pull requests where a missed item costs most.

## Briefing a reviewer

**Write the threat model first.** Reviews converge only once the brief says
whom the code guards against. The Ruby floor reader (ADR-011) drew fourteen
adversarial reviews, each finding a new way of writing a floor that a line
reader missed, until the ADR said it guards against an owner's honest
mistake and that deliberate indirection is a recorded limit; after that the
rounds converged. State it plainly in the brief:

- Contract parsing and static readers: an owner's honest mistake, never
  deliberate obfuscation; a shape the reader cannot follow fails closed, and
  a hostile file never takes the run down.
- Executed-check confinement: the check is hostile. It wants to read a
  secret, write outside its copy, outlive its run, or make the report lie.

**Give the reviewer:** the pull request and commit, the threat model, the
ADR, the area's catalogue, and the tools here. Tell it to verify by running:
every finding needs a reproduction against the commit, on the platform it
claims, and a finding that does not reproduce is not a finding.

**Never show a reviewer an earlier round's answers** when the point is to
measure or to find what is left: not the previous findings, not the fix
list, not the ground truth of an evaluation. A reviewer that sees answers
confirms them. (The catalogues are classes, not answers; see below.)

**Ask for this report format:**

```
Verdict: MERGE | CHANGES

1. [blocking | should-fix | nit] One-line title
   What: the defect, and which claim (code, docs, report) it breaks.
   Repro: exact commands and the output they printed, on <platform>.
   Fix: what would close it (optional).
2. ...

Checked and clean: the classes tested that held, one line each.
```

The "checked and clean" list is what lets the next round, and the
catalogue, know what was covered.

## Growing a catalogue

After each round, every confirmed finding becomes a catalogue entry, in the
same pull request as its fix or the next one:

- **Phrase it as a class, not as the bug.** "A descriptor the parent
  inherited reaches the check", not "`close_others` was missing in
  `BoundedCommand#start`". The class is what the next change can repeat;
  the specific bug is fixed.
- **Give it a one-line "how to test"** that a reviewer can run without
  knowing the old answer.
- **Credit its source:** the pull request and round that found it, e.g.
  `(#33 r2)`.
- Add to an existing class rather than duplicating it, and add a class for
  a whole new shape. A finding that was rejected as out of scope belongs in
  the ADR's limits, not here.

A catalogue that grows only by class stays short enough to walk in one pass,
and it is not an answer key: a reviewer still has to find where, in this
change, a class applies.
