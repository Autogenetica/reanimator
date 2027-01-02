# frozen_string_literal: true

require "open3"

module Reanimator
  # A deliberately tiny, read-only wrapper around the git CLI. Reanimator
  # never mutates a repository during observation or discovery, so this helper
  # only ever runs inspection commands and returns nil rather than raising when
  # git is absent or the command fails - a repository without git history is a
  # fact to record, not a crash.
  module Git
    # Settings that keep a read-only command from running a program.
    SAFE_CONFIG = %w[safe.bareRepository=explicit core.fsmonitor=false log.showSignature=false].flat_map { |setting| ["-c", setting] }.freeze

    # What points git at another repository, or adds settings, from the
    # environment (`git rev-parse --local-env-vars`).
    NO_REPOSITORY = %w[GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_OBJECT_DIRECTORY GIT_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE
      GIT_GRAFT_FILE GIT_INDEX_FILE GIT_NO_REPLACE_OBJECTS GIT_REPLACE_REF_BASE GIT_PREFIX GIT_SHALLOW_FILE GIT_COMMON_DIR GIT_NAMESPACE].to_h { |name| [name, nil] }.freeze
    # And without the user's own settings, which can change what a diff shows.
    ALONE = {**NO_REPOSITORY, "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1"}.freeze

    module_function

    # @param root [String] repository working directory
    # @return [Boolean] whether the path is inside a git working tree
    def repository?(root)
      capture(root, "rev-parse", "--is-inside-work-tree") == "true"
    end

    # @return [String, nil] the origin remote URL, if any
    def origin_url(root)
      capture(root, "config", "--get", "remote.origin.url")
    end

    # Forges whose repositories are named owner/repo (GitLab adds subgroups),
    # case-insensitively, with or without .git. Only these are normalised.
    FORGES = %w[github.com gitlab.com bitbucket.org].freeze
    FORGE_HOST = FORGES.map { |host| Regexp.escape(host) }.join("|")
    # What URL userinfo may hold, as an allow-list: RFC 3986 unreserved
    # characters, sub-delims and percent-escapes. Nothing that ends or
    # redirects the authority - [ ] ? # / @ \ or whitespace - can appear, so
    # git and curl reach the host this pattern reads.
    USERINFO = %r{[\w.~%!$&'()*+,;=-]+}
    # A path segment, never "." or "..", which transports resolve differently.
    SEGMENT = %r{(?!\.{1,2}(?:/|\z))[\w.-]+}
    # Only the forms the forges themselves hand out: https with an optional
    # token on the default port, ssh://git@ on port 22, and git@host:path. Any
    # other spelling - another user, another port, an unusual scheme - is
    # compared exactly instead of guessed at.
    FORGE_REMOTE = %r{\A(?:https://(?:#{USERINFO}(?::#{USERINFO})?@)?(?<host>#{FORGE_HOST})(?::443)?/|
                       ssh://git@(?<host>#{FORGE_HOST})(?::22)?/|
                       git@(?<host>#{FORGE_HOST}):)
                     (?<path>#{SEGMENT}(?:/#{SEGMENT})+)/?\z}xi
    # Prefix for remotes compared exactly; forge identities never contain "=".
    EXACT = "="

    # Which repository a remote URL names. On the known forges, the standard
    # ways of reaching one repository - SSH or HTTPS, with or without a token,
    # any case, with or without .git - share one identity. Every other remote
    # is compared exactly, apart from surrounding whitespace: off the forges,
    # users, ports, case, .git and path anchoring can each name a different
    # repository, and guessing wrong would report "no drift" against another
    # repository's snapshot. The cost is that a self-hosted forge, or an
    # unusual spelling of a forge remote, checked over a different transport
    # is refused - the safe direction.
    #
    # @param url [String, nil]
    # @return [String, nil] e.g. "github.com/org/repo", or "=git@host:/srv/repo"
    def remote_identity(url)
      return if url.nil?

      text = url.strip
      # Case-insensitive matching folds some non-ASCII letters (a Kelvin sign
      # for K), so only an ASCII remote is a candidate for normalising.
      forge = text.ascii_only? && FORGE_REMOTE.match(text)
      return "#{EXACT}#{text}" unless forge

      "#{forge[:host].downcase}/#{forge[:path].delete_suffix(".git").downcase}"
    end

    # @return [Boolean] whether an "upstream" remote is configured, a strong
    #   local hint that the repository is a maintained fork
    def upstream_remote?(root)
      !capture(root, "config", "--get", "remote.upstream.url").nil?
    end

    # @return [String, nil] the current branch name
    def current_branch(root)
      branch = capture(root, "rev-parse", "--abbrev-ref", "HEAD")
      branch unless branch == "HEAD"
    end

    # @return [Time, nil] author time of the most recent commit
    def last_commit_at(root)
      iso = capture(root, "log", "-1", "--format=%cI")
      Time.parse(iso) if iso && !iso.empty?
    rescue ArgumentError
      nil
    end

    # @return [Boolean] whether the history was fetched only in part, as
    #   actions/checkout does by default. Its commits are not the repository's.
    def shallow?(root)
      capture(root, "rev-parse", "--is-shallow-repository") == "true"
    end

    # @return [Integer, nil] number of commits, a cheap activity signal
    def commit_count(root)
      count = capture(root, "rev-list", "--count", "HEAD")
      Integer(count) if count
    rescue ArgumentError
      nil
    end

    # @return [Array<String>] tracked files (fast, respects .gitignore); empty
    #   when git is unavailable
    def tracked_files(root)
      out = capture(root, "ls-files")
      out ? out.split("\n") : []
    end

    # Names repositories this run reads, before any of them is read. What the
    # user's environment leads to (PATH, GEM_HOME) can lie in one while git is
    # asked about another: a second repository of a portfolio, or the
    # disposable copy a repair is graded in.
    def distrust(*paths)
      paths.flatten.compact.each { |path| distrusted.concat(work_trees(path) - distrusted) if File.directory?(path.to_s) }
    end

    # Every work tree a repository of this run could have supplied something
    # from: this one's, those named so far, and the one Reanimator was started
    # in, which direnv may have set the environment for.
    # @return [Array<String>]
    def repositories(root)
      here = work_tree(Dir.pwd)
      here = nil unless File.exist?(File.join(here, ".git")) && !home?(here)
      (work_trees(root) + distrusted + (here ? work_trees(here) : [])).uniq
    end

    # The user's PATH without what a repository could supply: a relative
    # entry (`bin`), which resolves against the directory Reanimator runs in,
    # and a directory in a work tree of this run, by the name given or the
    # real one (direnv's `PATH_add bin`, in a monorepo at its top). Git gets
    # it as its PATH too, for the helpers it runs.
    # @return [Array<String>]
    def trusted_path(root)
      trees = repositories(root)
      CheckEnvironment.entries(ENV.fetch("PATH", SystemTools.search_path)).select do |dir|
        dir.start_with?("/") && [File.expand_path(dir), real(dir)].compact.none? { |place| held?(place, trees) }
      end
    rescue SystemCallError
      []
    end

    # The user's git, or nil. A `git` that is itself a link into a repository
    # is the repository's.
    # @return [String, nil]
    def executable(root)
      trees = repositories(root)
      trusted_path(root).map { |dir| File.join(dir, "git") }
        .find { |path| File.file?(path) && File.executable?(path) && !held?(real(path), trees) }
    rescue SystemCallError
      nil
    end

    # Every work tree this directory belongs to, by the name given and the
    # real one: its own, the main one a linked worktree was made from, the
    # superproject of a submodule, and any that it lies in.
    # @return [Array<String>]
    def work_trees(root)
      given = File.expand_path(root.to_s)
      [given, File.realpath(given)].uniq.each_with_object([]) do |dir, seen|
        tree = work_tree(dir)
        add_with_owners((tree != dir && home?(tree)) ? dir : tree, seen)
      end
    end

    def add_with_owners(tree, seen)
      return if tree.nil? || seen.include?(tree)

      seen << tree
      add_with_owners(owner(tree), seen)
      add_with_owners(container(tree), seen)
    end

    # The work tree whose .git holds this one's, if its .git is a pointer.
    def owner(tree)
      directory = git_directory(tree)
      top = directory && directory.b[%r{\A(.+?)/\.git/(?:worktrees|modules)/}n, 1]
      top && work_tree(real(top) || top)
    end

    # The work tree this one lies in: a submodule's superproject, whatever its
    # own .git looks like. Not a home that is itself a repository (of
    # dotfiles): what is in it is the user's.
    def container(tree)
      return if tree == "/"

      outer = work_tree(File.dirname(tree))
      outer if File.exist?(File.join(outer, ".git")) && !home?(outer)
    end

    def home?(dir) = Confinement::Linux.homes(ENV.to_h).any? { |home| within?(home, real(dir) || dir) }

    def distrusted = (@distrusted ||= [])

    # Where a work tree's repository is: its .git, or what that points to.
    # @return [String, nil]
    def git_directory(tree)
      git = File.join(tree, ".git")
      return (git if File.directory?(git)) unless File.file?(git)

      target = File.binread(git, 4096).to_s[/\Agitdir: (.+)$/n, 1]
      target && File.expand_path(target.force_encoding(Encoding.default_external), tree)
    rescue SystemCallError
      nil
    end

    # The nearest directory at or above this one that holds a .git, or this
    # one when none does.
    def work_tree(dir)
      top = dir = File.expand_path(dir)
      top = File.dirname(top) until File.exist?(File.join(top, ".git")) || top == "/"
      (top == "/") ? dir : top
    end

    # As bytes, since a path need not be text.
    def within?(path, dir) = path.to_s.b == dir.b || path.to_s.b.start_with?("#{dir}/".b)

    # Whether a place is in one of these directories, by name or because a
    # directory above it is the same one: macOS shows /Users under
    # /System/Volumes/Data as well, and a bind mount gives a second name too.
    def held?(place, dirs)
      return true if dirs.any? { |dir| within?(place, dir) }

      known = dirs.filter_map { |dir| identity_of(dir) }
      above = [place.to_s]
      above << File.dirname(above.last) until ["/", "."].include?(above.last)
      above.any? { |dir| dir != "/" && known.include?(identity_of(dir)) }
    end

    def identity_of(path)
      File.stat(path).then { |stat| [stat.dev, stat.ino] }
    rescue SystemCallError
      nil
    end

    def real(path)
      File.realpath(path)
    rescue SystemCallError
      nil
    end

    # Runs a read-only git command, returning trimmed stdout or nil on any
    # failure. stderr is discarded - callers treat "no answer" as the signal.
    def capture(root, *args)
      require "time"
      program = executable(root) or return
      # What a repository could have git run even so: a directory committed
      # in the shape of a bare repository brings its own config, whose
      # fsmonitor is a program; and a user who has log show signatures would
      # have it run gpg.
      stdout, _stderr, status = Open3.capture3({"PATH" => trusted_path(root).join(File::PATH_SEPARATOR)}, program,
        *SAFE_CONFIG, "-C", root.to_s, *args)
      return nil unless status.success?
      value = stdout.strip
      value.empty? ? nil : value
    rescue Errno::ENOENT
      nil
    end
  end
end
