# ADR-015: `reanimate owner/repo`: pick a path, and loops carry it out

- Status: Accepted; the first path is built up to the pull request
- Date: 2026-12-30

## The product

A person types `reanimate codenamev/slimer`, sees what state it is in, picks
a path such as "bring it back to active development", and it happens. The
owner decided on 2026-12-30 that the tool does the work, not only the
diagnosis and the proof. The research behind it is not repeated here.

## Three layers

| Layer | What it is | Who writes it |
| --- | --- | --- |
| **Path** | What the owner wants, as an ordered set of loops | ships with the tool; anyone can write one |
| **Loop** | One job: when it runs, how it looks, what it may change, how it is proven | the same |
| **Kernel** | Schedule, agent adapters, limits, proof, publishing, record | this gem only |

A loop is data and a brief. It cannot run with more than the kernel gives it,
so a loop taken from a stranger is a prompt with a small, visible licence.

### Paths

| Path | Loops |
| --- | --- |
| Bring it back to active development | revive, modernise, secure, docs, backlog, compare, release; then those of "keep it working" and "help me maintain it" |
| Keep it working, nothing new | watch, revive when broken, secure, compatible updates |
| Keep it secure | alerts, audit, patch release |
| Improve quality | tests first, then simplify, then speed |
| Upgrade based on competition | compare, propose, build what the owner accepts |
| Help me maintain it | triage, answer drafts, review, release notes |
| Retire it | last working release, notice in the registry, archive |

Paths combine, and `reanimate` run again changes them. A path maps to a
`LifecycleIntent`, so the contract and the proof follow from the choice.

### A loop

One Markdown file in `.reanimator/loops/`, or named from another repository.

```markdown
---
name: compare
when: monthly                # or: after: revive | on: check-failed | on: issue
look: none                   # a command whose exit status says if there is work
may:
  change: []                 # paths a patch may touch
  open: [issue]              # issue | pull-request
  network: true
limits: {minutes: 30, issues: 1}
proof: []                    # checks beyond the contract
next: [build-accepted]       # loops to wake when this one produced something
---
Read WORLD.md. Find the three to five closest projects. Name what their users
get and ours do not, with links. Recommend one, with its cost.
```

- **`look` runs before any agent.** No work, no model call.
- **`next` and `after` make the graph.** It is data, so it can be drawn and
  checked for cycles before anything runs.
- **`may` only narrows.** The safety floor, protected paths and the owner's
  limits are applied after it, as for every layer.

## What the kernel does for every loop

1. Check the login, the limits and the pull request cap, before spending.
2. Run `look`. Stop if there is nothing to do.
3. Give the agent the brief, WORLD.md and a copy of the code. Take back a
   patch, or text for an issue, or "a person is needed" with the reason.
4. Prove it elsewhere, without the agent: the contract holds, no less is
   proven than before (ADR-014), and changes to tests are named.
5. Publish within `may`, by a job that never runs the project's code.
6. Record what was proposed and what the owner did with it.

**Agents are adapters: text goes in, edits as data come out** (`TextAgent`,
`Mending`). The agent has no tools at all. It names the files it needs,
Reanimator shows them, applies its edits and runs the suite. So any model that
can answer fits, and a hostile README has nothing to steer. This is not
theory: codex, with its shell switched off, still offered the user's mail and
saved cards through connected apps. Every feature it lists is switched off by
name, and a version that no longer lists those is not used.
The first run uses the agent the person already has on their machine, with its
own login; nothing of it is read or stored.

## Three languages from the start

Ruby, Rust, and TypeScript or JavaScript. What differs is data (`Ecosystem`):
the files that show it, the commands that install, test and update, its
toolchain image, its registry. No loop and no kernel code names a language.
Each brought a case the others would have hidden:

- `mojombo/chronic` (Ruby): 128 open issues, a last RubyGems release in 2013.
- `ogham/dog` (Rust): tests live inside the source, so none can be seen
  without a run, and its CI is a file for a service that no longer runs it.
- `rough-stuff/rough-notation` (TypeScript): its test script is npm's
  placeholder. There is nothing to prove a repair with, so the first job is to
  write tests that pin what it does today.

### What the first runs showed (2026-12-30, in containers)

| Project | As it is | With dependencies updated | Then |
| --- | --- | --- | --- |
| `slimer` | does not install | one library missing | four added lines |
| `chronic` | tests fail | tests fail | one word in a test helper; 184 tests pass |
| `dog` | does not build | **works** | nothing |
| `rough-notation` | builds; no tests | - | tests first |
| `git-commander` | **works** | - | a release: 30 changes never reached its users |

A project can also be healthy and still be dead to its users. `git-commander`
passes its tests, and RubyGems still serves the version of 2020. So the first
look compares the registry with the repository (`PublishedPackage`), and
"bring it back" ends in a release, which only the owner approves.

So the revive loop tries what needs no judgement first (`Revival`), and an
agent gets only what is left. Two of the three that needed a repair needed it
in their tests' own setup, which must be allowed and always be named: the rule
is "no less is proven", not "no test file changes".

Installing runs a stranger's code with the network, and testing runs it
without (`Workbench`). Both are containers without capabilities, with limits,
and with nothing else of the machine.

### What mending showed (2026-12-30)

`chronic`, `slimer` and `dog` came back in 32 to 117 seconds, `slimer` with
either agent. Passing once was not enough: every fix for `slimer`, the one made
by hand included, failed in 3 to 5 of 60 test orders, from a fault of 2021 in
its tests. The suite is now run up to 60 times, and an unlucky order goes back
to the agent. One agent then found the cause, and its fix held in 100 fixed
orders. The other's passed 60 times by luck and fails in 3 of the 100. So the
report says how often it passed, and never "fixed for good".

### One command, and answers

The first version had an option for each stage (`--check`, `--mend`,
`--open PATCH`), which made a person carry a file between them. The owner
turned that down: `reanimate owner/repo` is the whole interface. It asks what
is wanted, does it, and asks once more before anything is proposed. A
proven change is kept before that question (`ProvenChanges`), so a "no" or a
closed terminal loses nothing, and the next run offers it. Without someone to
ask, nothing is run (`Conversation`).

### The first pull request (2026-12-30)

`reanimate` proposed the change to `slimer` as pull request 9.
Its CI did not run: that workflow starts only when a review is asked for or a
draft is marked ready, and it names Rubies the new lockfile no longer fits. A
project can have CI that never sees the change it should judge, so repairing
CI is a loop of its own (`modernise`), and has to say what it changes: CI files
are off limits to every other loop.

## GitHub does the work where it is free

| Need | GitHub feature | Watch out |
| --- | --- | --- |
| First look | one GraphQL query through `gh` | alerts only for those who can write |
| Consent to set up | a pull request; closing it means no | personal repositories block pull requests from workflows by default |
| State at a glance | one pinned issue, edited in place | never a new issue per run |
| A batch of decisions | sub-issues, and checkboxes in an issue | check who ticked |
| Steering | labels, and commands in a comment | only from those who can write |
| Running | Actions, free on public repositories | schedules stop after 60 days without activity |
| One engine, many projects | reusable workflows | the caller sets the permissions |
| Approving a release | an environment with a required reviewer | "no" reads as a failed run |
| Dependencies and alerts | Dependabot, dependency graph, CodeQL, secret scanning | loops act on them, not beside them |
| What must not change | rulesets, CODEOWNERS | on the project, not in a prompt |
| Provenance of a release | artifact attestations | useful only if verified |
| A public record | Pages | static |
| Showcases | forks | their schedules start disabled |

## Borrowed

- *From Repo Assist:* work is weighted by what the repository needs now, not
  only by turn; a cap switches to looking after its own open pull requests;
  one rolling summary issue; a small memory file with a schema; commands in a
  comment.
- *From project loops:* the charter approved by merging it; no judgement in
  the dispatcher; decisions sent in batches with a recommendation; a spend
  limit per session; "no verdict" kept apart from "no"; a login check first.

## Showing it on other people's projects

In forks, clearly marked as demonstrations, with their licence and history
kept. Nothing is opened upstream, published to a registry or presented as a
successor unless the maintainers ask.

## What the project under repair cannot decide

Hostile readings of this change found where a project could have: a lockfile
made into a link, a count kept in a file it can write, its suite rewritten
while it was installed, and a patch whose text named other files than were
tested. So:

- It is installed in a Docker volume, never in a directory of the user's
  machine. An earlier version mounted such a directory and put files back in it
  before each run; hard links, pipes, modes and large files all got past that,
  and a project could keep it from being deleted.
- Each run of the suite gets a container of its own, a fresh copy of what
  installing left, and over it every file as it would be proposed, made anew.
  Files that installing added stay, as they would for anyone who installs it.
  If that cannot be done, or installing changes a lockfile that would be
  proposed, nothing is proven.
- For Rust, what can be built is built once before the runs, without the
  network. So a build script of the project decides what is compiled, as it
  does for anyone who builds it.
- The project as it would be proposed is mounted for reading only. The clone
  says nothing of who made it: git would write the user's name and address
  into its log.
- Its files are reached by the host only through `ProjectFiles`: by the one
  spelling the disk has, without following a link.
- A file of the change that installing writes anew (something built, or in
  `node_modules`) proves nothing: whoever installs the project gets the other.
- A suite that passes with fewer tests than were seen to run, in the failing
  run or a later one, proves nothing, whichever file took them out. This is
  compared for each time a runner said what it ran, not as a sum: the tests of
  a runner that is reached only now would stand in for lost ones. Tests that no
  run has shown cannot be missed: where the failing run stopped before any, or
  before a later runner, only the rules about files help. Nor does a number say
  which set it counts: where a failing set is taken out, the next can have as
  many. So the person is told the numbers before and after, and is pointed to
  every changed file that is not source in its usual place, or a name for a
  dependency. That list is short on purpose: what is missing from it is pointed
  out once too often, not once too little.
- How often the suite passed is counted by Reanimator.
- A failure of Docker is no verdict on the project, and asks no agent.
- What is shown, kept and sent is one comparison of two trees
  (`ProjectPatch`). No text is parsed to find it.
- The question to open a pull request comes after the change and the words
  that would be sent. A private project's text goes to an agent only after an
  answer given in person, `--yes` or not.

What stays the project's own word is its test output. A project can claim that
its suite passed, as it can have a suite that checks nothing. The report says
what was run and what the suite said, not that the code is right.

## Experimental

Four review rounds closed what a hostile project could do. What kept coming was
ordinary projects taken for broken: a toolchain it pins, a second language,
another lockfile. There is no end to layouts, so the command is called
experimental, and a project it gets wrong is an issue, not a reason to hold it
back. What stays blocking: what a project can reach, what is sent or opened
without an answer, and a proof that is none.

## Beside the paused `submit` rung

`reanimator repair` still writes nothing, and `submit` stays paused: it would
open pull requests unattended, trusting what an earlier process left. Here a
person sees the change and the words, and answers, in the process that proved
it. No code of the project has run in that process, nor can it reach it: the
containers hold neither the login nor the state directory. `--yes` gives that
answer beforehand, and is the person's to give.

## Order

The plan is [issue 44](https://github.com/Autogenetica/reanimator/issues/44),
in the order that bringing back `license_finder` by hand took: who may
publish, CI as it was, a release that changes nothing, the contributions that
waited, and only then modernising.
