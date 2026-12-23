# frozen_string_literal: true

require "pathname"

module Reanimator
  # Bundler's files with their credentials left out (ADR-010).
  #
  # A config file holds both what a check needs and what it must never see:
  # `bundle config set --local path /bundle` and `bundle config set
  # github.com user:token` land side by side, as BUNDLE_PATH and
  # BUNDLE_GITHUB__COM. Bundler reads a credential from any key named after a
  # host or source URL, and also keeps mirror URLs here, so no list of
  # credential names could be complete. Only the settings Bundler itself
  # names (its BOOL_KEYS, NUMBER_KEYS, ARRAY_KEYS and STRING_KEYS) are kept,
  # and a local git override (`local.<gem>`) whose value is a directory; a
  # key Bundler adds later is dropped until it is listed.
  #
  # Bundler writes one `KEY: "value"` per line. Any other line - a list item,
  # a value continued on the next line, a key Bundler would not write - is
  # dropped, rather than guessed at. A file too large to be one Bundler
  # wrote, or holding a NUL byte, is not read at all: the caller hides it
  # whole.
  #
  # The git sources Bundler caches keep the credential too: the bare clone's
  # `config` holds a `url` with `user:token@` in it. Those are filtered
  # the same way, with the userinfo taken out of every URL.
  module BundlerConfig
    SETTINGS = %w[
      allow_offline_install auto_clean_without_path auto_install cache_all cache_all_platforms clean
      default_install_uses_path deployment disable_checksum_validation disable_exec_load
      disable_local_branch_check disable_local_revision_check disable_shared_gems disable_version_check
      force_ruby_platform forget_cli_options frozen gem.changelog gem.coc gem.mit git.allow_insecure
      global_gem_cache ignore_messages init_gems_rb inline lockfile_checksums no_install no_prune
      path_relative_to_cwd path.system plugins prefer_patch print_only_version_number
      setup_makes_kernel_gem_public silence_deprecations silence_root_warning update_requires_all_flag verbose
      cooldown jobs redirect retry ssl_verify_mode timeout
      only with without
      bin cache_path console default_cli_command gem.bundle gem.ci gem.github_username gem.linter gem.rubocop gem.test
      gemfile lockfile path shebang simulate_version system_bindir trust-policy version
    ].freeze

    # As Bundler spells them in a file: `.` is `__`, `-` is `___`.
    KEPT = SETTINGS.map { |name| "BUNDLE_#{name.gsub(".", "__").gsub("-", "___").upcase}" }.freeze

    # `local.<gem>`, kept only when it names a directory: a host such as
    # local.example would be spelled the same, and its value is a token.
    LOCAL = /\ABUNDLE_LOCAL__[A-Z0-9_]+\z/

    SETTING = /\A(BUNDLE_[A-Z0-9_]+):[ \t]+(\S.*)\z/

    # Larger than any file Bundler or git writes for one project.
    MAX_BYTES = 64 * 1024
    MAX_LINES = 1000

    # How much of a config is searched for where it has Bundler install, and
    # how many such places are followed. More than that cannot be told, and
    # the caller must not take it for none.
    MAX_SEARCHED = 1024 * 1024
    MAX_PLACES = 100

    # A line Bundler may read as naming one, however it is written: Bundler
    # indents, quotes and comments more freely than it writes.
    PLACE = /\A[ \t]*(?:BUNDLE_PATH|BUNDLE_CACHE_PATH): ?(.*)\z/n

    # Where Bundler keeps its bare clones of git sources, under an install
    # directory (`<path>/ruby/<version>` or a GEM_HOME), and under its user
    # cache (`~/.bundle/cache`, or BUNDLE_USER_CACHE itself); and the same for
    # its plugins, which it keeps in a `plugin` directory beside a config.
    GIT_CACHES = ["", "plugin/"].product(%w[cache/bundler/git/*/config ruby/*/cache/bundler/git/*/config cache/git/*/config git/*/config]).map(&:join).freeze

    # Up to the last @ before the path, since a password may hold one too.
    USERINFO = %r{(\w[\w+.-]*://)([^/\s]*)@}

    # text    - the file as a check may see it
    # dropped - how many lines were left out
    Filtered = Struct.new(:text, :dropped)

    module_function

    # A Bundler config file as a check may see it, or nil when it cannot be
    # told apart: unreadable, too large, or not text Bundler wrote.
    # @param root [String, nil] the directory a relative `local.*` path is
    #   read from; without one, only an absolute path is kept
    # @return [Filtered, nil]
    def read(path, root: nil) = contents(path)&.then { |text| filter(text, root: root) }

    # A cached git source's config without the userinfo in its URLs, or nil
    # as for {read}.
    # @return [Filtered, nil]
    def read_git(path) = contents(path)&.then { |text| filter_git(text) }

    # @param text [String] a Bundler config file's contents
    # @return [Filtered]
    def filter(text, root: nil)
      lines = lines_of(text).map(&:chomp)
      kept = lines.select { |line| line == "---" || kept?(line, root) }
      dropped = lines.count { |line| !line.strip.empty? } - kept.size
      Filtered.new(kept.map { |line| "#{line}\n" }.join, dropped)
    end

    # @param text [String] a git config file's contents
    # @return [Filtered]
    def filter_git(text)
      lines = lines_of(text)
      stripped = lines.map { |line| line.gsub(USERINFO) { "#{$1}#{address_user($1, $2)}" } }
      kept = stripped.reject { |line| line.match?(/extraheader/i) }
      Filtered.new(kept.join, (stripped.size - kept.size) + lines.zip(stripped).count { |line, after| line != after })
    end

    # The user in `ssh://git@host` is part of the address; whatever stands
    # there in any other URL may be a token.
    def address_user(scheme, userinfo)
      scheme.match?(/\A(git\+)?ssh:/i) ? "#{userinfo[/\A[^:]*/]}@" : ""
    end

    # The directories a config may have Bundler install and cache into. A
    # relative one is read from each directory given: the one with the
    # Gemfile. Every way Bundler could read a line is followed, since what is
    # found is only searched, and one that is missed keeps its credentials.
    # @param path [String] the config
    # @return [Array<String>, nil] nil when it cannot be told: the file is
    #   there but cannot be read, is too large, or names too many
    def install_paths(path, roots: [])
      return [] unless File.file?(path)

      text = File.binread(path, MAX_SEARCHED + 1).to_s
      return if text.bytesize > MAX_SEARCHED

      places = text.split(/\r?\n/n).filter_map { |line| line[PLACE, 1] }.uniq
      return if places.size > MAX_PLACES

      places.flat_map { |value| readings(value) }.uniq
        .flat_map { |place| place.start_with?("/") ? [place] : roots.filter_map { |root| expanded(place, root.b) } }.uniq
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR
      []
    rescue SystemCallError, IOError
      nil
    end

    # A value with and without what may be a comment, space or quotes.
    def readings(value)
      [value, value.split("#", 2).first.to_s].flat_map { |text| [text, text.strip] }
        .flat_map { |text| [text, unquoted(text), text.delete("\"'")] }.uniq.reject { |text| text.strip.empty? }
    end

    def expanded(path, root)
      File.expand_path(path, root)
    rescue ArgumentError # a ~user who does not exist
      nil
    end

    def unquoted(value) = value[/\A(["'])(.*)\1\z/, 2] || value

    # A file's lines as text, whatever bytes it held.
    def lines_of(text) = text.dup.force_encoding(Encoding::UTF_8).scrub("").lines

    def kept?(line, root)
      key, value = line.match(SETTING)&.captures
      return false unless key
      return KEPT.include?(key) unless key.match?(LOCAL)

      directory?(unquoted(value), root)
    end

    def directory?(value, root)
      return false unless value.start_with?("/") || root

      expanded(value, root || "/").then { |path| !path.nil? && File.directory?(path) }
    end

    # The file's text, or nil when it is unreadable, over the bounds, or
    # holds a NUL byte. Never reads more than MAX_BYTES.
    def contents(path)
      return unless File.file?(path)

      text = File.read(path, MAX_BYTES + 1)
      return if text.nil? || text.bytesize > MAX_BYTES || text.include?("\0") || text.count("\n") > MAX_LINES

      text
    rescue SystemCallError, IOError
      nil
    end

    # Every Bundler config file under a directory, hidden directories
    # included, but never inside a .git: each `.bundle/config` beside a
    # Gemfile, `<dir>/<app_config>/config` for a relative
    # BUNDLE_APP_CONFIG, which Bundler reads against each app root, and any
    # other file named `config` that starts as Bundler writes one. Links
    # are listed too, so a caller can replace one.
    # @return [Array<String>] absolute paths
    def under(root, app_config: nil) = Walk.fetch(root, :configs, app_config) { search(root, app_config) }

    def search(root, app_config)
      places = [".bundle/config"]
      app_config = Pathname.new(app_config.b).cleanpath.to_s if relative?(app_config)
      places << "#{app_config}/config" if relative?(app_config) && !app_config.start_with?("..")
      (in_tree(root, places) + in_tree(root, ["config"]).select { |path| written_by_bundler?(path) }).uniq
    end

    # Whether a file named `config` starts as Bundler writes one, so a
    # config written under a BUNDLE_APP_CONFIG Reanimator's environment does
    # not name is found too.
    def written_by_bundler?(path)
      File.file?(path) && File.read(path, 256).to_s.b.match?(/\A(---[ \t]*\r?\n)?BUNDLE_[A-Z0-9_]+:/)
    rescue SystemCallError, IOError
      false
    end

    # The config of every git repository under a directory tree: the bare
    # clones Bundler caches, wherever it put them (`cache/bundler/git`, or
    # `vendor/cache/<gem>-<sha>` with cache_all before 2.6), and any other,
    # known by the HEAD beside it. A nested .git is one too: actions/checkout
    # leaves a token in its `extraheader`.
    def git_caches_under(root)
      Walk.fetch(root, :git) do
        in_tree(root, ["cache/bundler/git/*/config"]) +
          in_tree(root, ["config", "config.worktree"], git: true).select { |path| File.file?(File.join(File.dirname(path), "HEAD")) }
      end
    end

    # Every cached git source's config Bundler keeps directly under an
    # install or cache directory, a source whose name starts with a dot
    # included.
    def git_caches_in(dir) = GIT_CACHES.flat_map { |place| at(dir, place) }

    # Where a directory outside the checkout that a link leads to may keep
    # what Bundler installed: as a shared `vendor`, `vendor/cache` or
    # `vendor/bundle`, as a project, or as a directory of projects. No deeper,
    # since a link may lead to /.
    SHARED = ["", "*/"].product(["", "cache/", "bundle/", "vendor/", "vendor/cache/", "vendor/bundle/"]).map(&:join).freeze

    # The config of each git repository at one of those places, and of those
    # Bundler caches there.
    def repositories_in(dir)
      directories_in(dir, SHARED).flat_map do |place|
        git_caches_in(place) + ["config", "*/config"].flat_map { |name| at(place, name) }.select { |path| File.file?(path) && File.file?(File.join(File.dirname(path), "HEAD")) }
      end.uniq
    end

    # Each Bundler config in such a directory.
    def configs_in(dir)
      directories_in(dir, ["", "*/"]).flat_map { |place| ["config", ".bundle/config"].flat_map { |name| at(place, name) } }.uniq.select { |path| written_by_bundler?(path) }
    end

    def directories_in(dir, patterns)
      patterns.flat_map { |pattern| at(dir, pattern) }.select { |path| File.directory?(path) }
    end

    # Every file or link at one of these places in any directory of a tree.
    # Names are compared as bytes, since a file name need not be text.
    def in_tree(root, places, git: false)
      directories = Dir.glob("**/*", File::FNM_DOTMATCH, base: root).map(&:b)
        .select { |relative| git || !relative.split("/").include?(".git") }
        .map { |relative| File.join(root.b, relative) }.select { |path| File.directory?(path) && !File.symlink?(path) }
      [root.b, *directories.map { |path| path.delete_suffix("/.") }].uniq
        .flat_map { |dir| places.flat_map { |place| at(dir, place) } }.uniq
        .select { |path| File.symlink?(path) || File.file?(path) }
    end

    # What is at a place under a directory, where a part of the place may be a
    # link, or `*`. Walked rather than globbed: on Linux Dir.glob raises at a
    # loop of links, and one that a repository commits must neither stop the
    # run nor hide what is beside it.
    # @return [Array<String>]
    def at(dir, place)
      place.b.split("/").inject([dir.b]) do |found, name|
        found.flat_map { |path| (name == "*") ? children(path).map { |entry| File.join(path, entry) } : [File.join(path, name)] }
          .select { |path| File.exist?(path) || File.symlink?(path) }
      end
    end

    def children(dir)
      Dir.children(dir).map(&:b)
    rescue SystemCallError
      []
    end

    def relative?(app_config) = !app_config.to_s.empty? && !app_config.start_with?("/")
  end
end
