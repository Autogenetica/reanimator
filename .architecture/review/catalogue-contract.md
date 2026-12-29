# Catalogue: reading the contract

Attack classes for anything that reads `.reanimator.yml`, a snapshot, or
another file the repository owner writes. **The threat model is an honest
mistake** (ADR-011): every shape a normal author writes must read correctly
or be refused with a message that says what to change; deliberate
obfuscation is a recorded limit, not a finding. Two outcomes are defects: a
crash (a backtrace instead of one `reanimator:` line), and a fail-open read
(a malformed value that loads as something weaker, so a check stops
blocking or a waiver applies).

Each entry is a class and a one-line way to test it. Run every test through
each command that reads the file (`contract`, `baseline`, `baseline
--execute`, `drift`, `drift --record`, `portfolio`, `gates`), not only the
one the change touches, and then look beyond this list. Sources name the
pull request and round that first found an instance; a bare `#32` is a
shape that pull request found and fixed before its first review.

## YAML itself

- **A value of the wrong scalar type.** Test: give each field a number, a
  boolean, `null`, a list and a mapping where it expects a name. (#32)
- **A Ruby-specific tag or symbol.** Test: `evaluator: :command`,
  `!ruby/object`, `!!binary`. (#32 r1)
- **Anchors and aliases.** Test: define a check with `&a` and reuse it with
  `*a`, including a merge key `<<: *a`. (#32 r1)
- **A key YAML does not read as a name.** Test: `on:`, `yes:`, `2:`, `~:`
  as keys at every level. (#32 r1)
- **Duplicate mapping keys.** Test: write the same key twice and see which
  one wins and whether anything says so. (#32, left alone on purpose:
  Psych keeps the last)

## Shapes

- **The wrong container.** Test: the whole file, and each section, as a
  list where a mapping is expected and the other way round, and as a bare
  string. (#32; #32 r2)
- **An empty container read as "nothing declared".** Test: `waivers: {}`,
  `checks: {}`, `acceptance: []`, and whether the result is a refusal or a
  silently empty contract. (#32 r2)
- **A key misspelt or misplaced.** Test: `criterion:` for `target:`, a
  check field one level too high; the message should name the right key.
  (#32)

## Blank versus absent

- **A blank value that fails open.** Test: give each field `""`, `"   "`
  and an empty value, and compare with leaving it out: a blank `run:` that
  runs nothing and passes, a blank `required:` that reads as optional, a
  blank `evaluator:` or `id:` that gets a default. (#32; #32 r2)
- **A truthy-looking value that is not a boolean.** Test: `required: yes`,
  `"true"`, `1`, `enabld`. (#32)

## Identity and overlap

- **Duplicate ids or targets.** Test: two checks with one id, two waivers
  naming one criterion (including through different keys), and whether
  order decides the outcome; overriding a profile criterion by declaring
  its id once must still work. (#32 r1)

- **A change blamed on the wrong cause.** Test: compare two readings of one
  contract that nobody changed: twice in a process, in a copy without `.git`,
  with an undeclared intent or profile, with an unnamed check. (#43 r1)

## Dates and expiry

- **A date that parses into something else.** Test: `expires: march`,
  `2030-02-30`, `20301231`, a `Time#to_s` string, a list or mapping holding
  a date, a timezone that moves the day. Only a YAML date or strict ISO 8601
  should read, and anything unreadable must block. (#32 r1, r2)

## Loading and process

- **A library loaded by the specs but not by the command.** RSpec's
  process has `time`, `date` and friends loaded; a fresh `exe/reanimator`
  may not. Test: run each CLI command in a fresh process
  (`ruby -Ilib exe/reanimator ...`), never only through the suite. (#32 r3)
- **A snapshot or other machine-written file that is malformed.** Test:
  hand-edit `.reanimator-snapshot.json` (wrong types, missing or extra
  fields, an older or newer shape) and run `drift`; it must refuse, not
  crash and not pass. (#33 r2)

## Over-refusal

- **A well-formed contract wrongly refused.** A fix that refuses too much
  is a defect too. Test: run every contract in `spec/fixtures`, this
  repository's own, and the examples in the README through every command
  after the change, and write the usual shapes a new owner would (quoted
  and unquoted strings, flow and block style, comments, a trailing
  document marker). (#32 r3)
