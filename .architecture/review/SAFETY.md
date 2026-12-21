# Keeping agents from taking the machine down

Claude Code's agents run repository code here on purpose: `--execute`,
`bin/ci`, the review harness, and fixtures written to attack confinement.
Advice to those agents ("don't run that on the host", "two agents at most")
is text they read, and an agent can ignore or route around it. The limits
below are enforced by something an agent cannot change.

## What happened (2026-12-18)

A reviewer of PR #34 wrote a fixture whose check was a fork bomb,
`sh -c 'b(){ b | b & }; b'`, and ran it with `--execute` under `balanced` on
the owner's Mac. Confinement was not proven for that run, so `balanced` fell
back to running the check unconfined on the host, where a macOS process has
no process limit of its own. It filled the 8000-per-user process table and
kept growing; nothing could fork, and the owner had to restart. Earlier the
same day five or six agents driving Docker and Apple container in parallel
had pushed OrbStack's CPU high enough that the owner quit it. The first
`fork: retry: Resource temporarily unavailable` was misread as an OrbStack
problem.

## The layers

| Layer | Enforced by | Stops | Does not stop |
| --- | --- | --- | --- |
| `claude-safe` | the kernel: a hard `RLIMIT_NPROC` and a utility CPU clamp, inherited by every subprocess and in-process subagent; not raisable by a non-root process | a fork bomb or runaway in Claude's own process tree, including an unconfined `--execute` | work run by other daemons (Docker/OrbStack, Apple container), or a Claude started without it |
| The guard hook (`script/safety/guard`) | Claude Code, before each Bash call | risky work (`--execute`, `bin/ci`, `script/review`, `docker`, `container`, `rspec`, `rake`) in a session not started under `claude-safe`; detaching (`nohup`, `setsid`, `launchctl`); `sudo`; changing limits or runtime settings; containers without `--pids-limit`/`--memory`; `--allow-unconfined`; edits to these safety files | commands inside a script it runs, or obfuscated commands. It is a tripwire; the kernel limit is the boundary |
| Deny rules (`.claude/settings.json`) | Claude Code's permissions | Claude editing the settings, the hook or the launcher | changes made through a reviewed pull request |
| Daemon caps | OrbStack's settings; `--pids-limit`, `--memory`, `--cpus` per container; Apple container's `--memory`/`--cpus` | a runaway inside Docker or a VM exhausting the host | an owner who raises them |
| The lab account (`script/safety/lab`) | macOS: per-user process limits and file permissions | hostile fixtures reaching the owner's process table or home | nothing short of a privilege escalation |
| `--allow-unconfined` (ADR-010, decision 1 as amended) | Reanimator | `balanced` silently running a repository's code unconfined | an owner who passes it; the hook refuses it from agents |

Why the guard checks the process limit: the hook runs as Claude's child, so
the hard limit it sees is Claude's. A session started without `claude-safe`
cannot pretend otherwise, so the work most likely to run hostile code simply
does not run there.

Why setup installs from origin/main: the hook and launcher are trusted only
as main's copies, the same rule as `bin/ci` and `script/review/*`. A branch
under review cannot weaken the guard by being checked out.

## Rules for agent work

- Hostile fixtures run only in the lab account, a capped container, or a
  remote (cloud) agent: never in the owner's account, under any posture.
- At most one Docker- or VM-heavy agent at a time, and two agents in all.
- Any fork failure, or a process count or load far above normal, stops every
  agent immediately, and the owner is told.

## Setting it up

```bash
script/safety/setup            # installs main's guard and claude-safe, then checks
alias claude=claude-safe       # add to ~/.zshrc
script/safety/setup --check    # in a Claude session: is it protected?
script/safety/lab              # prints the steps for the lab account (needs sudo)
```

Until setup has run, the hook blocks every Bash call in this repository and
says why. Claude started from the desktop app or an IDE does not go through
`claude-safe`, so the guard refuses its risky commands.
