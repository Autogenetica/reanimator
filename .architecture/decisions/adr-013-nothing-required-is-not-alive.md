# ADR-013: A contract that requires nothing is not Alive

- Status: Accepted
- Date: 2026-12-15

## Context

Alive is meant to be earned: "all due obligations have fresh passing
evidence". `ProofOfLife` read that as "no required criterion failed or is
unproven", which a contract with no required criteria satisfies without
proving anything. The `generic` profile is such a contract: its README and
licence checks are optional, so are its security checks under the default
`balanced` posture.

Running the baseline over real public repositories made the cost concrete.
`psf/requests` and `sindresorhus/got`, which Reanimator cannot yet speak for,
read `ALIVE` with `Verified Vitality Rate: 100% (0/0 required)`, on the very
first, read-only run. ADR-012 had met the same hole from the other side: a
crashed detector let a gem fall back to `generic` and read Alive. It closed
that path, not the rule behind it.

## Decision

- A `maintain` or `incubate` contract with no required criterion reads
  **Unproven**. Only these two intents can reach Alive, so only they change.
  `monitor`, `preserve`, `upstream` and `ignore` still read Sleeping, which
  reports the owner's choice, not evidence that the code works. `retire` is
  untouched.
- A required criterion the owner waived still counts as required: the owner
  made an attributable decision about a real check, and the waiver rules
  (accepted risk, kept out of the rate) continue to apply.
- The baseline report prints the rate as `n/a (no required checks)`, or
  `n/a (no required check left to verify, …)` when every required check is
  waived, and never as 100%. `Baseline#verified_vitality_rate` keeps returning
  1.0 for an empty set, so the arithmetic, and the library API, are unchanged.
- The report says why nothing was proven and shows the `acceptance.checks`
  entry that gives the contract something to prove.
- The exit status is unchanged: 0. No required check is failing or unproven,
  so nothing needs a human, and the state alone is honest.

## Alternatives considered

- **Exit 2 for a contract that requires nothing.** Fail-closed in the
  strictest sense, and it would make the gap impossible to ignore in CI.
  Rejected: exit 2 means "a human is needed to resolve a blocking finding", and
  here there is none to resolve. It would also fail every non-Ruby repository
  that tries Reanimator in CI, until it writes a contract, which is a cost of
  using the tool, not a finding about the repository. The state, not the exit
  status, is what must stop lying.
- **Give `generic` a required check, such as the README.** It would make the
  vacuous case disappear from the profile list, and replace it with a worse
  one: a README is not evidence that code works, so Alive would be earned by a
  document. It also leaves the rule open for any contract built later with no
  required check.
- **Treat Sleeping intents the same way.** Rejected because Sleeping does not
  claim proof. If that changes, so should this ADR.
- **Return `nil` from `verified_vitality_rate`.** Truer, but every caller and
  aggregate would have to handle it, for a value only the report prints.
