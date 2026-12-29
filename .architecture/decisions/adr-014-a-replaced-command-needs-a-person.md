# ADR-014: A replaced command needs a person, and a repair may prove no less

- Status: Accepted
- Date: 2026-12-29

## Context

Two verdicts said more than Reanimator could know. Both were found by an
independent review of 0.4.0's code.

- **Drift called any change from one command to another benign,** "a
  differently spelled command". The specification's own example is
  `bundle exec rspec` becoming `bin/rspec`, and that is harmless. But
  `bundle exec rspec` becoming `true` got the same verdict, and CI passed it.
- **A repair was accepted when no check that had been verified was unresolved
  afterwards.** A check that was no longer there is not unresolved, so a patch
  that made one disappear, or replaced what it runs, passed.

Whatever changes a repository, a person or an agent, can turn a failing check
green by weakening it. Telling that apart from a repair is what Reanimator is
for.

## Decision

1. **A changed command of a required check is a policy change.** Whether two
   commands prove the same thing cannot be decided by reading them, and "we
   could not tell" is never proof. The person who meant it re-records the
   snapshot in the same pull request, as for every other policy change. For
   an optional check it stays benign, since nothing rests on it.
2. **A repair is accepted only if the contract after the patch proves no
   less.** The contracts before and after are compared by the same
   `DriftDetector`, and one policy change refuses the repair and is named in
   the run's reason. Every required check verified before must also be
   verified after, not merely "not unresolved", if the copy can answer for
   it: an inspection that already fails there without the patch, of git
   history or of a file left out as a secret, is not held against it. Both contracts are read from
   the disposable copy, with and without the patch: it has no git history and
   no declared secrets, so what is inferred there can differ from the
   checkout, and the first version blamed the patch for that.
3. **What an inspection inspects counts as its command does.** Snapshots
   record a criterion's `target`; one recorded before has none to compare.

## Alternatives considered

- **Recognise harmless spellings** (`bin/rspec`, `rspec`, `rake spec`).
  Rejected: `bin/rspec` is a file in the repository and may do anything, so
  the list would vouch for what it had not read.
- **Compare what the commands printed, or how many tests ran.** Worth having,
  and a different feature: it needs a run of both, and a format per tool.
- **Flag only known no-ops** (`true`, `:`, `exit 0`). Rejected: it catches the
  careless case and lets `rspec spec/one_spec.rb` through.
- **Check in the repair only that no criterion id disappeared.** Rejected: it
  misses a replaced command, a check made optional and a narrowed matrix,
  which the detector already judges.

## Consequences

- A real rename of a required command now fails `drift` until the snapshot is
  re-recorded. That is the price of the first decision, and one command.
- A check without an `id` is named by its place in the list. It had another
  name in each reading, so nothing about it could be compared.
- **Limits.** A test suite can still be weakened with its command unchanged,
  by deleting tests or loosening them. A required check that had no command
  and gains one, `true` included, reads as more proof. Nothing here sees
  either.
