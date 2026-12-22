# Keeping agents from taking the machine down

Claude Code's agents run repository code here on purpose: `--execute`,
`bin/ci`, the review harness, and fixtures written to attack confinement.
Advice to those agents ("don't run that on the host", "two agents at most")
is text they read, and an agent can ignore or route around it. The layers
below are enforced by something other than the agent. The rules for agent work
further down are still advice, and say so.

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
| The guard hook (`script/safety/guard`) | Claude Code, before each Bash call | risky work (`--execute`, any `reanimator` command, `bin/ci`, `script/review`, `docker`, `container`, `rspec`, `rake`) in a session not started under `claude-safe`; detaching (`nohup`, `setsid`, `launchctl`); `sudo`; changing limits or runtime settings; `docker run`/`create` without positive `--pids-limit`, `--memory` and `--cpus`, and Apple `container` without the last two; Docker commands it does not recognise, including `build` and `compose up`; `--allow-unconfined`; changes to these safety files | commands inside a script it runs, or obfuscated commands; a session whose checkout does not register it (below). It is a tripwire; the kernel limit is the boundary, except for containers, which have only this and the daemon caps |
| Deny rules (`.claude/settings.json`) | Claude Code's permissions | Claude editing the settings, the hook or the launcher | changes made through a reviewed pull request |
| Daemon caps | OrbStack's settings; `--pids-limit`, `--memory`, `--cpus` per container, which `bin/ci` and `script/review/linux` always set; Apple container's `--memory`/`--cpus` | a runaway inside Docker or a VM exhausting the host | an owner who raises them |
| The lab account (`script/safety/lab`) | macOS: per-user process limits and file permissions | hostile fixtures reaching the owner's process table or home | a fixture using up CPU, memory or disk, which the account does not cap; a privilege escalation |
| `--allow-unconfined` (**not built yet**: PR #34 will amend ADR-010, decision 1) | Reanimator, once merged | `balanced` silently running a repository's code unconfined. Until then it still does on a Mac, where the process limit is all that contains it | an owner who passes it; the hook already refuses it from agents |

Why the guard checks the process limit: the hook runs as Claude's child, so
the hard limit it sees is Claude's. A session started without `claude-safe`
cannot pretend otherwise, so the work most likely to run hostile code simply
does not run there.

Why setup installs from origin/main: a branch under review cannot weaken the
installed hook or launcher by being checked out.

What a branch *can* do is not call the hook. Claude Code reads the hook and
the deny rules from `.claude/settings.json` in the directory the session was
started in. A session started in a worktree of a branch cut before PR #37, in
a subdirectory, or in a checkout switched to such a branch has no guard and no
warning; only the kernel limit still holds. So start Claude at the root of a
checkout of main, merge main into older branches before working on them, and
run `script/safety/setup --check`, which reports a checkout that does not
register the hook. Registering it in the owner's user settings would cover
every checkout, but would also apply these rules to every other project; that
is the owner's choice.

A hook that crashes, cannot start or times out lets the call through unless
its registration sets `"onFailure": "block"`, as main's does (Claude Code 2.1.295
or later).

How the guard reads a command: it splits it as a shell would, follows
substitutions, subshells, heredocs, common wrappers (`env`, `time`, `timeout`,
`xargs`, `bundle exec`, `rtk`) and text given to a shell, and judges the command
words. It blocks a command whose quotes, substitutions or heredocs do not
close. In a session without claude-safe's limit, any mention of risky work in
the text is enough to block, however it is used.

It does not follow variables, aliases, the contents of scripts and
files, a wrapper it does not know, or text a program or substitution produces
for a shell (`curl … | sh`, `bash -c "$(cat x)"`). A program passed inline to
an interpreter (`ruby -e`, `python3 -c`) is not read either: one whose text
mentions running a container is refused, whatever caps it gives, but one that
builds the command from parts, or comes on stdin, passes. Nor does it see what
a group prints into a shell (`(echo x) | bash`), or `orb create`, `podman` and
other runtimes. For Docker and Apple container it works from lists of what is
known to be harmless: any other subcommand, and any `run` option it does not
know, is refused. It checks that caps are given, not that they are sensible,
and does not judge mounts, capabilities or namespaces.

## Rules for agent work

Nothing enforces these; they are what each agent's brief must say.

- Hostile fixtures run only in the lab account, a capped container, or a
  remote (cloud) agent: never in the owner's account, under any posture.
- Such a fixture starts with `[ -e /etc/reanimator-review-sandbox ] || exit
  99`, a file `script/review/linux` creates in its container, so it does
  nothing if it ends up on the host. Exit 99 means "did not run", never
  "held". (The lab account has no such file; a fixture for it checks
  `id -un` instead.)
- Scratch repositories are made with `--template=`. On 2026-12-21 two
  reviewers of PR #35 each wrote a test `pre-push` hook into a clone, where
  the owner's git template had put a link to their dotfiles; it became the
  hook of every repository on the machine.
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
