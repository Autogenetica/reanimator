# ADR-013: Alive needs a verified check that runs the code

- Status: Accepted
- Date: 2026-12-15

## Context

Alive is meant to be earned: "all due obligations have fresh passing
evidence". `ProofOfLife` read that as "no required criterion failed or is
unproven", and four kinds of contract satisfied it without proving the code
works:

- **Nothing required.** The `generic` profile's README and licence checks are
  optional, and so are its security checks under the default `balanced`
  posture. Run over real public repositories, `psf/requests` and
  `sindresorhus/got`, which Reanimator cannot yet speak for, read `ALIVE` with
  `Verified Vitality Rate: 100% (0/0 required)` on the first read-only run.
  ADR-012 met the same hole when a crashed detector dropped a gem to
  `generic`; it closed that path, not the rule behind it.
- **Every required check waived.** A waiver turns a failure into accepted
  risk, which does not block. With all of them waived nothing was verified,
  and the run still read Alive.
- **Only security evidence required.** Under `strict`, `SECURITY.md`, a
  Dependabot file and a gitleaks workflow read `ALIVE 100% (3/3)` with nothing
  executed: Alive earned by documents about controls.
- **Only inspections required.** The built-in `rails-legacy` profile requires
  a README and intact git history. Declared with `maintain`, it read
  `ALIVE 100% (2/2)` on a read-only run.

## Decision

A `maintain` or `incubate` contract reads **Alive only when at least one
required check that runs the code is verified**. Checks that run the code are
those whose evaluator is `command` or `http_smoke`. The rest inspect files and
history: `documentation_check`, `repository_integrity`, `security_evidence`,
`support_matrix`. They show the repository is kept, not that the code works.
Otherwise, with nothing failing or waiting on evidence, it reads
**Unproven**.

The list is an allowlist (`AcceptanceCriterion::EXERCISING_EVALUATORS`), so
an evaluator added later earns nothing until someone decides it runs the
code. `http_smoke` is on it because it would, but today it cannot verify
anything: Reanimator does not start services, so it reports unavailable.

Not every command runs the code either. `bundle check` runs Bundler,
`standardrb` a linter, `yarn build` a bundler, and `gem build` RubyGems; a gem
whose suite is waived would otherwise read Alive on those. The profiles mark
such commands `runs_code: false` - `ruby-gem`'s `dependencies`, `lint` and
`build`, `rails-app`'s `assets`, and `constrained-hardware`'s `package-build`
- so, where required, they still block when they fail, but none can earn
Alive.
A command the owner declares counts: Reanimator cannot tell what an arbitrary
command runs, and the owner answers for the contract. The exception is a
check declared under the id of one of those profile commands, such as
re-pinning `build` to one gemspec. It is still that obligation, so it keeps
the mark.

- Only these two intents can reach Alive, so only they change. `monitor`,
  `preserve`, `upstream` and `ignore` still read Sleeping, which reports the
  owner's choice, not evidence. `retire` is untouched.
- A waiver still keeps a failure from blocking and out of the rate. It
  cannot stand in for proof: a contract whose checks of the code are all
  waived reads Unproven, and one with a waived check beside a verified one
  reads Alive as before.
- An inspection is never proof, whoever declared it. It still blocks when it
  fails, and still counts in the rate, but cannot earn Alive. This is the
  same reason the profile's own inspections cannot.
- `Baseline#verified_vitality_rate` is `nil` when no required check is left to
  rate. JSON prints `null`, and the text report prints `n/a (no required
  checks)`, or `n/a (no required check left to verify, …)` when every required
  check is waived. It is never printed as 100%. When the rate exists but
  covers no check that runs the code, the report says so beside it
  (`100% (3/3 required; none runs the code)`), so a full score of upkeep is
  not read as proof.
- `Baseline#proof_gap` gives the one sentence that explains this Unproven, and
  every surface that explains a state prints it. When no required check runs
  the code at all, it is given even while other findings are open, such as a
  shallow clone's history; otherwise fixing those would only show, a run
  later, that the contract can never be Alive. The surfaces: the baseline report, the
  GitHub check and Actions summary, `repair`'s no-op reason, and the
  portfolio's gap list. When no check of the code exists, the baseline report
  also names the profile and shows how to declare one, or to mark an existing
  check `required: true`.
- The exit status is unchanged, 0: no required check is failing or unproven,
  so no finding needs a human.

## Alternatives considered

- **Exit 2 when nothing proves the code.** Fail-closed in the strictest
  sense, and impossible to miss in CI. Rejected: exit 2 means "a human must
  resolve a blocking finding", and here there is none. It would also fail
  every non-Ruby repository that tries Reanimator in CI until it writes a
  contract. That is a cost of using the tool, not a finding about the
  repository. The state, not the exit status, is what must stop lying.
- **Only treat "nothing required" as Unproven.** This was the first version.
  Review showed it left the all-waived and security-only contracts Alive, so
  the rule moved from "something required" to "something of the code
  verified".
- **Give `generic` a required check, such as the README.** A README is not
  evidence that code works, so Alive would be earned by a document, the
  failure the security-only case shows. It would also leave the rule open for
  any later contract with nothing required.
- **Count security controls as proof.** Rejected: they show a control exists,
  not that the code runs. They stay required where the posture says so, and
  they still block when missing.
- **Exclude only security controls, and count every other required check.**
  This was the second version. Review showed `rails-legacy` under `maintain`
  reading Alive from a README and the git log, so the rule moved from a
  denylist of one evaluator to an allowlist of the ones that run the code.
- **Count every command.** The third version. Review showed a `ruby-gem`
  with its test suite waived reading Alive on `bundle check` and `gem build`,
  so the profiles now mark the commands that only resolve or package the code.
  Documenting the case instead was turned down: it would leave this ADR's
  headline false. Review then found the same in an owner re-declaring
  `build`, and in making the optional `lint` required, so the mark covers
  every profile command that does not run the code and passes to an owner
  check under the same id.
- **Let an owner-declared inspection count.** Simpler to explain, but an
  owner declaring their README required is still a README. It would also make
  the same check prove the code when declared and not when a profile adds it.
- **Keep returning 1.0 for an empty rate.** An earlier draft kept it on the
  grounds that only the text report printed the rate. That was untrue:
  `--format json` carries it to every consumer, where 1.0 read as 100% for
  exactly the cases this ADR calls n/a.
- **Treat Sleeping intents the same way.** Rejected because Sleeping does not
  claim proof. If that changes, so should this ADR.
