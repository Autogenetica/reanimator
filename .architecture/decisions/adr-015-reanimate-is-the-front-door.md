# ADR-015: `reanimate owner/repo` is the front door

- Status: Proposed
- Date: 2026-12-29

## Context

The goal is that a person types `reanimate codenamev/ai-software-architect`
and is walked through setting a project up and keeping it alive. On
2026-12-29 that repository showed how far 0.4.0 is from it:

- It takes a directory, not a name.
- On a clone it says "unproven" and asks for a hand-written contract, though
  the project's CI runs five one-line checks in two folders across three Node
  versions. `Detectors::Commands` reads the root of Ruby and npm projects;
  `Detectors::GitHubActions` reads the matrix and the security actions of a
  workflow, not what its jobs run.

**What CI says was measured first.** The workflows of 15 public repositories
in Ruby, JavaScript, Python, Go and Rust (8 of the owner's, 7 well known)
were read for one-line `run:` steps in jobs that a push or a pull request
starts, leaving out installs. In 13 of them such a step runs the tests:
`bundle exec rake`, `npm test`, `make ci`, `go test ./...`, `uv run … tox run`.
The two others have no CI (`eliza`) and a command built from workflow
expressions (`ripgrep`). Many also have jobs that must not be offered as
checks: releases, issue bots, uploads, paid evaluations.

## Decision (proposed)

`reanimate` is a second executable of this gem. It composes what exists and
adds no second way to judge anything.

1. **Look.** Fetch the repository without running anything of it. Say what it
   is, what its CI checks, and how the last run on its default branch went.
2. **Ask** only what evidence cannot answer: is it still maintained, and which
   of these checks must always pass? Each has a suggested answer.
3. **Prove.** Two kinds of proof, never merged in a report:
   - *Reported by CI:* a named run passed, on a commit, on a date. It needs
     no execution, so it works in every language on the first run.
   - *Proven here:* run confined by Reanimator, where it can be today.
4. **Set up.** Show the contract, snapshot and CI step as a diff. Write them
   to a branch of a clone when told to, and open a pull request when told
   to, and only where the user can push. For any other repository it ends
   with the report.
5. **Sustain.** The CI step runs `drift`, so nothing quietly proves less, and
   later judges changes that agents propose.

### Rules

- A CI step becomes a *candidate*, never a check by itself; the person picks.
  Offered are literal one-line steps, with their folder, of jobs that a push
  or a pull request starts. Not offered: steps with an expression, a secret or
  a condition, and anything that installs, publishes, deploys or uploads.
  Those are listed as "seen, not offered", since silence would read as none.
- A repository is hostile until its owner says otherwise. Steps 1 and 2 run
  none of its code, and what they quote is printed as every report is.
- The setup pull request is not the paused `submit` rung. It holds files that
  Reanimator wrote from the person's answers, no repository code has run in
  the process that holds the credential, and it is made with the user's own
  `gh`. `submit` stays paused.

## Not in the first version

- Running checks of other languages confined. It needs their toolchain images
  and a confined install step (ADR-010, decision 7, for more than Bundler).
- Hosted CI other than GitHub Actions, multi-line scripts, reusable workflows.
- Any agent, and any merge.

## Alternatives considered

- **A detector per language first.** Rejected as the start: CI already names
  the command, the folder and the versions, in every language.
- **Ask an LLM to read the project.** Later, perhaps, to phrase or to rank.
  What is offered must be a line the project wrote, or it proves nothing.
- **Treat a green CI run as proof like any other.** Rejected: Reanimator did
  not see it, and CI can be weakened by the change it judges.
- **Open setup pull requests anywhere.** Rejected: maintainers have had enough
  of pull requests nobody asked for.

## Open question

How long a CI run stays evidence. Proposed: it must be of the default
branch's latest commit, and the report always shows its date.
