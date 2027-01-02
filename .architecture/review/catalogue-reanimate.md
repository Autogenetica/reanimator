# Catalogue: bringing a stranger's project back

Attack classes for `reanimate`: a project nobody here knows is installed and
tested, an agent without tools answers with edits, and a pull request is opened
with the user's login. **The project is hostile**: it controls its files, their
names, its manifests, install scripts, tests and output. **The user is honest**,
and relies on what the command and the pull request say. Docker's shared kernel
is accepted, and so is that a suite's output is the project's own word.

Each entry is a class and a one-line way to test it; then look beyond the
list. Sources name the pull request and round that first found an instance.

## What is proven is what is proposed

- **A run does not test the files that would be proposed.** Test: from the
  install command, replace a tracked file by a hard link, a link, a pipe, a
  directory, nothing, and other bytes; change a mode; do it to a file over the
  size limit and to one with an odd name. Then leave a file from one run that
  the next one finds. (#62 r1)
- **What the suite wrote is taken for what was resolved.** Test: rewrite the
  lockfile from the install command, and from the suite, and compare what was
  tested with what is proposed. (#62 r1)
- **A path is resolved twice, and the project changes what is between.** Test:
  put chains of links, not only one, in the place of the project's directory
  and its home. (#62 r2)
- **This machine cannot hold the tree.** Test: commit two names that differ in
  case, or in how an accent is written, one of them a failing test. (#62 r2)
- **Whoever installs the change gets something else.** Test: change a file that
  the install command writes, tracked or in `node_modules`, and run the
  project's own steps in their usual order. (#62 r5)
- **Tests leave the run by another file.** Test: a module line, a Makefile, a
  runner's settings; compare how many ran before and after. (#62 r5) With two
  runners in one suite, and with a change kept while the project gained tests.
  (#62 r6) Let a runner that is reached only after the change have as many
  tests as the first one lost. (#62 r7) Take out the failing set, where the
  next one has as many: the person must be told to look. (#62 r8) Do it in a
  README whose examples are run, a `.txt` and a source file. (#62 r9)
- **Expected results are rewritten, not the assertion.** Test: snapshots of
  each runner. (#62 r5)
- **A fix removes what installing made.** Test: after any change to how files
  are put back, look for `node_modules` and a built extension in the run.
  (#62, found while fixing)
- **The checkout is not the committed bytes.** Test: `.gitattributes` with
  `eol`, `ident` and a filter that the user has configured. (#62 r1)
- **A change that is none, or a passing fault of the network, is credited.**
  Test: fail the first install only. (#62 r1)

## Rules about paths and edits

- **Another spelling of a path gets past a rule.** Test on a Mac: other case,
  and the other Unicode form, for CI files, CODEOWNERS, lockfiles and tests;
  and read the finished change against the same rules. (#62 r1)
- **A list of ways to check something is taken for all of them.** Test: remove
  a check in each test library's less common forms, over several lines, and by
  returning before it. Whatever is said of it must hold for the ones missed.
  (#62 r1)
- **A file is not known for what it is by its name.** Test: put a test, a
  lockfile and a CI file of every service under the names and in the folders
  ordinary projects use, and change each. (#62 r2) Then tests inside source
  files, and examples in comments that are run. (#62 r4)
- **An edit that is accepted cannot be proposed.** Test: a file that is a
  program, a path under a file, a name too long; the agent must be told at
  once, before the work. (#62 r2)

## The host

- **A tool of the user's leaves their name where the project can read.** Test:
  set an identity in git's settings, fetch, and search every file the
  containers get, `.git` included. (#62 r3)
- **Reading or writing the copy waits, or never ends.** Test: pipes, sockets
  and endless files wherever the host opens one. (#62 r1)
- **The project decides whether its copy can be deleted.** Test: directories
  without permissions, and paths longer than the system allows. (#62 r1)
- **Docker's own failure reads as the project's.** Test: stop each `docker`
  command in turn, with the daemon away and with no space left, and see that
  no agent is asked. Then end the project's command with Docker's number.
  (#62 r1) Fail only the start of a container, kill one from outside, close
  the connection in the middle, and mount a directory that Docker cannot see.
  (#62 r2)
- **Cleaning up is itself interrupted.** Test: send Ctrl-C every few hundredths
  of a second across the end of an attempt, once and twice; look for volumes
  and containers. (#62 r2)

## What a person is told, and agrees to

- **The pull request says more than is known.** Test: for each sentence, make
  the run in which it is false. (#62 r1)
- **An early step's account outlives the step.** Test: let a later round undo
  an earlier one, and read what changed. (#62 r1)
- **A run that stopped halfway does not say what it left.** Test: fail and
  interrupt at each request to GitHub, then run it again. (#62 r1)
- **Work is done that cannot be used, or is lost at the end.** Test: an
  archived project, one the user cannot write to, a state directory that
  cannot be written, a large file that nobody changed. (#62 r1)
- **More is sent to the agent than was agreed.** Test: read the first prompt
  for a private project beside the question that was asked. (#62 r1)
  Read it with a failure that names files, too. (#62 r3)
- **A key pressed earlier answers a later question.** Test: in a
  pseudo-terminal, type `y` during the work. (#62 r3)
- **The change is not needed.** Test: let the project pass unchanged by the
  time its change is proposed, minutes or weeks later. (#62 r3)
- **An ordinary project is taken for a broken one.** Test: the usual layouts of
  each language: no lockfile, another tool's, tests in other places. (#62 r3)
  A pinned toolchain, a second language beside it, submodules, a program that
  asks for the user's name. (#62 r4)
- **A runner's own words are misread.** Test: the real output of each runner,
  in colour, with tests skipped, suites skipped, and none run. (#62 r4)
- **The reason given is not the reason.** Test: have every edit refused, and
  read why it stopped. (#62 r3)
- **The person approves something other than what they see.** Test: NUL, a lone
  CR, U+2028, zero-width and direction-changing characters in an edit, and git
  settings of the user's that change a diff. (#62 r2)
- **Text that is escaped still acts where it is rendered.** Test: put
  mentions, `GH-1`, addresses and hashes through GitHub's own renderer
  (`gh api markdown`), not only through a pattern over the source. (#62 r2)
- **Not seen is reported as not there.** Test: tests in subfolders, another CI
  service, a registry that does not answer, a check still running. (#62 r1)

## What answers

- **An outside program answers in a shape it never gives.** Test: make `gh`,
  the registry and the agent print nothing, `null`, a list, and far too much,
  hang up, and succeed without an answer. (#62 r2)
- **The user's environment points git elsewhere.** Test: export `GIT_DIR` and
  `GIT_INDEX_FILE` of a repository with staged work, run, and look at it.
  (#62 r2)
- **A limit of GitHub's is met halfway.** Test: text longer than it takes; no
  branch may be made first. (#62 r2)
- **Project text ends the marks it is quoted in.** Test: print the prompt's
  own closing mark. (#62 r2)
