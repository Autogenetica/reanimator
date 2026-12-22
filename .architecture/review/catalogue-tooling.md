# Catalogue: tools that judge a tree

Attack classes for `bin/ci`, `script/review/linux`, `script/review/mutate`
and anything else that runs a change and says whether it passes. **The tree
under test is hostile**: it wants to pass when it should fail, reach the
maintainer's files, network or host, poison a later run, or outlive its own.
**The person running the tool is honest and makes mistakes**: a leftover
variable, an empty argument, an odd path, Ctrl-C at a bad moment. A mistake
must fail closed or say so.

Each entry is a class and a one-line way to test it; then look beyond the
list. Sources name the pull request and round that first found an instance.
`spec/review/` holds regression specs, with a stand-in for Docker.

## What gets tested

- **The environment redirects the tool to another repository.** Git exports
  `GIT_DIR` to hooks, and it overrides `git -C`. Test: run each tool from a
  pre-push hook in a linked worktree; compare the commit it tested, and the
  real repository before and after. (#35 r8)
- **A short ref name means something else.** Test: fetch a fork carrying a
  tag named `origin/main`, and make a local branch of that name; see whose
  copy of each tool runs. (#35 r9)
- **A variable quietly changes what is reviewed.** Test: set each variable
  the tools read to another checkout, and to nothing; the output must name
  the tree. (#35 r9)
- **A tracked path is a directory of untracked files.** Test: commit a
  gitlink over an ignored directory, and look for its files in the copy.
  (#35 r8)
- **An empty selection passes.** Test: give every option that selects work
  an empty value, a lone comma and an unknown name; none may exit 0 having
  checked nothing. (#35 r1, r8)
- **The tool runs the tree's copy of itself, or of a helper.** Test: edit
  each tool in turn and see which copy runs, and what it says ran. (#35 r2,
  r8)

## The verdict

- **The tree forges the verdict.** Test: print the tool's own last line, a
  carriage return, and `\e[8m` from a Rakefile or spec, then fail; read
  standard output alone, its last line, and the exit status. (#35 r8)
- **A crash, or an earlier summary, counts as a result.** Test: print a
  summary with a failure, then one without, then exit non-zero. (#35 r1, r8)
- **The harness's own failure reads as the tree's result.** Test: misspell a
  harness option, break its temporary directory, and see what the caller
  reports. (#35 r5, r9)
- **A documented command loses the exit status.** Test: run every command
  the docs give with a failing case, and print `$?`. (#35 r8)

## The maintainer's machine

- **The host runs something for the tree outside the container.** Filters
  (Git LFS), hooks and merge drivers from the user's git configuration run
  during a clone or checkout. Test: commit a `.gitattributes` and
  `.lfsconfig` that name a local listener. (#35 r8)
- **A container flag loosens the machine under it.** Test: as the user the
  tree runs as, open `/proc/sys/kernel/core_pattern` and
  `/proc/sysrq-trigger` for writing, and write nothing. (#35 r8)
- **Root runs a program from a directory the tree can write.** Test: have
  the Gemfile leave a `sort` or `bash` that logs `id` in every writable
  directory of `PATH`. (#35 r9)
- **The tree is given the maintainer's credentials or private branches.**
  Test: configure an `insteadOf` with a fake token and an unpushed branch,
  and look for both from a spec. (#35 r9)
- **Root follows a link the tree left.** Test: have the Gemfile replace a
  file that a later root step writes with a link. (#35 r8, found while
  fixing)
- **Output, time or disk is unbounded on the host.** Test: print a few
  hundred megabytes and watch the tool's memory and temporary files. (#35 r8)

## Lifetime

- **An interrupt lands while a container is being created.** Its client
  finishes creating it after cleanup removed nothing. Test: signal the
  tool, and its process group, every few hundredths of a second across the
  start; look for containers, volumes and temporary directories. (#35 r8)
- **Cleanup deletes what a variable names.** Test: set each variable the
  tool uses internally to a directory you made, and see if it survives.
  (#35 r8)
- **An interrupted or failed run says less than a finished one.** Test:
  interrupt at every stage and read the last line. (#35 r5, r8)
