# frozen_string_literal: true

require "tmpdir"
require "fileutils"

module Reanimator
  # Disposable-workspace helper (specification section 12: "disposable
  # workspaces", section 14: "all commands run in a disposable workspace"). It
  # copies a repository into a throwaway directory so an agent can work, and so
  # evaluation can run, without ever touching the original source. The agent's
  # workspace and the evaluation workspace are always distinct copies - verifier
  # isolation by construction.
  module Isolation
    module_function

    # Copies a repository root into a fresh temp directory (excluding .git),
    # yielding the copy to the block and removing it afterward. Without a block
    # it returns the path and the caller owns cleanup.
    #
    # Symlinks are copied as links, and a link that leads out of the copy -
    # absolute, or relative past its root - is left out: a check must prove
    # the repository, not whatever a link points at, and an absolute link
    # would lead back into the original working tree.
    #
    # Bundler's files are copied with their credentials left out
    # ({BundlerConfig}): each `.bundle/config`, in hidden directories too, and
    # `<dir>/<BUNDLE_APP_CONFIG>/config` for a relative BUNDLE_APP_CONFIG,
    # since `bundle config set --local` writes a source's token there,
    # untracked, beside the `path` a check needs; and the config of each git
    # source Bundler cached under the copy (a `vendor/bundle`), whose URL
    # holds the token. A link to one is replaced by the filtered file, since
    # Bundler would follow it, and what it linked to is filtered too. One
    # that cannot be read safely - too large, or holding a NUL byte - is
    # emptied.
    # @param app_config [String, nil] BUNDLE_APP_CONFIG, from Reanimator's own
    #   environment
    #
    # Where Reanimator's environment names one of these files inside the
    # checkout (`GEMRC=$PWD/.gemrc`, direnv's GEM_HOME), its copy is treated
    # as the file itself would be on the host: configs filtered, a gemrc
    # emptied, credentials left out.
    #
    # A secret the contract declares inside the checkout is left out, rather
    # than masked in the copy: the checks of a run share it, and one could
    # move a masked file's directory for the next to read.
    #
    # A confined check runs in the copy at the checkout's own path, so for it
    # the links that lead out are put back (`links_out:`): a venv's python, a
    # shared vendor/bundle. They reach nothing the checkout's own path did not
    # reach, and nothing outside is writable there. An unconfined check never
    # gets them.
    #
    # The order matters. Links out go first, so nothing after them can be led
    # out of the copy, and are put back last, so nothing rewrites what they
    # lead to. And every change is made by {remove} or {replace}, which refuse
    # a place outside the copy: what is changed here is named by the
    # repository, and runs before any confinement.
    # @param env [Hash] Reanimator's own environment
    # @param secrets [Secrets]
    # @param links_out [Proc, nil] whether a link that leads to a real path is
    #   put back; without it, none is
    # @param links_of [String, nil] the checkout `root` was itself copied
    #   from, without its links out, whose links are put back instead
    # @param keep [Proc, nil] whether the copy must stay once the block is
    #   done, since something may still be writing to it: a directory swapped
    #   for a link while it is removed would have what it leads to removed
    def copy(root, env: CheckEnvironment.base, app_config: env["BUNDLE_APP_CONFIG"], secrets: Secrets.none, links_out: nil, links_of: nil, keep: nil)
      root = File.expand_path(root)
      destination = Dir.mktmpdir("reanimator-iso", temporary_directory(root, *links_of))
      begin
        Dir.children(root).each do |child|
          next if child == ".git"

          FileUtils.cp_r(File.join(root, child), File.join(destination, child), dereference_root: false)
        end
        links = drop_links_out(destination)
        git_files = drop_git_files(destination)
        report_left_out(leave_out_secrets(destination, root, secrets, env), "the declared secret(s)")
        report_left_out(leave_out_credentials(destination, root, env), "the credential file(s)")
        report_filtered(filter_bundler_files(destination, app_config) + filter_named_files(destination, root, env, app_config))
        source = links_of || root
        links = links_missing(root, source) if links_of
        back = links_out ? put_back(links, destination, source, links_out) : []
        report_dropped(links.keys - back + git_files)
      rescue Exception # standard:disable Lint/RescueException - nothing may leave the copy behind
        FileUtils.remove_entry(destination, true)
        raise
      end

      return destination unless block_given?

      begin
        yield destination
      ensure
        if keep&.call
          Reanimator.logger.warn("Left the disposable copy #{names([destination])} in place: what a check started may still be " \
            "writing to it. Remove it once `container ls -a` lists no reanimator container.")
        else
          FileUtils.remove_entry(destination, true)
        end
      end
    end

    # Puts back each link whose end a check can reach. One that leads to
    # nothing, or to where a check has a private directory instead (/tmp),
    # stays out: a suite makes a `tmp` of its own where there is none, and
    # cannot where a link dangles.
    # @param links [Hash{String=>String}] each link's place in the copy, and
    #   where it leads, as written
    # @return [Array<String>] the places of those put back
    def put_back(links, destination, source, reachable)
      back = links.select do |place, target|
        path = at(destination, place)
        ending = Git.real(at(source, place))
        # Its directory may have been left out, with a declared secret.
        next if ending.nil? || !reachable.call(ending) || File.exist?(path) || File.symlink?(path) || !in_copy?(path, destination)

        File.symlink(target, path)
        true
      end.keys
      unless back.empty?
        Reanimator.logger.warn("#{back.size} link(s) lead outside the repository, and the check can read what they lead to, " \
          "not write it: #{names(back)}")
      end
      back
    end

    # Never inside the checkout, where the copy would be copied into itself,
    # nor under /dev, which confinement replaces.
    # @raise [PolicyViolation] when the checkout holds every such directory
    def temporary_directory(*checkouts)
      held = [*checkouts.map { |root| File.realpath(root) }, "/dev"]
      [Dir.tmpdir, "/tmp", "/var/tmp"].find { |dir| (real = Git.real(dir)) && held.none? { |place| Confinement::Linux.inside?(real, place) } } ||
        raise(PolicyViolation, "#{names(checkouts)} holds every temporary directory, so no disposable copy can be made outside it.")
    end

    # Whether an entry's directory, through every link, is in the copy.
    # The entry itself may be a link: it is what gets removed or replaced.
    def in_copy?(path, destination)
      Git.within?(File.realpath(File.dirname(path)), File.realpath(destination))
    rescue SystemCallError
      false
    end

    # @raise [PolicyViolation] when the entry is not in the copy
    def remove(path, destination)
      refuse_outside(path, destination)
      FileUtils.remove_entry(path)
    end

    # Replaced rather than written into: the file may be a link, or one its
    # owner made read-only.
    # @raise [PolicyViolation] when the entry is not in the copy
    def replace(path, text, destination)
      refuse_outside(path, destination)
      mode = File.stat(path).mode & 0o777
      File.delete(path)
      File.write(path, text, perm: mode)
    end

    def refuse_outside(path, destination)
      return if in_copy?(path, destination)

      raise PolicyViolation, "Refused to change #{names([path])}, which is outside the disposable copy."
    end

    # Removes the copy of each declared secret in the checkout.
    # @return [Array<String>] the copy-relative paths removed
    def leave_out_secrets(destination, root, secrets, env)
      home = env["HOME"].to_s.empty? ? Confinement::Linux.homes(env).first : env["HOME"]
      leave_out(secrets.expanded_paths(home), destination, root)
    end

    # Removes the copy of each credential file the environment names in the
    # checkout.
    # @return [Array<String>] the copy-relative paths removed
    def leave_out_credentials(destination, root, env)
      leave_out(Confinement::Linux.located(env, origin: root)[:credentials], destination, root)
    end

    # The deepest places first, so a file is gone before its directory is.
    # One may be another by a second name, and gone with it.
    def leave_out(paths, destination, root)
      copies(paths, destination, root).sort_by { |path| -path.count("/") }
        .each { |path| remove(path, destination) if (File.exist?(path) || File.symlink?(path)) && in_copy?(path, destination) }
        .map { |path| relative(path, destination) }
    end

    # Where the copy holds each of these places of the checkout, for those it
    # does: what each really is, and what it is called. Each is built from
    # the copy's path, and must be there by its real directory as well: what
    # is listed here is removed or rewritten.
    def copies(paths, destination, root)
      roots = [root, File.realpath(root)].map(&:b).uniq
      paths.flat_map { |path| [Git.real(path), File.expand_path(path)] }.compact.map(&:b).uniq
        .filter_map { |path| (from = roots.find { |dir| path.start_with?("#{dir}/".b) }) && "#{destination.b}#{path.delete_prefix(from)}" }.uniq
        .select { |path| (File.exist?(path) || File.symlink?(path)) && in_copy?(path, destination) }
    end

    def relative(path, destination) = path.b.delete_prefix("#{destination}/".b)

    # Removes every link in the copy that leads out of it: an absolute
    # target, a relative one that climbs past the root, or one whose real
    # path - through other links - lies outside, or cannot be found. Every
    # link is judged before any is removed. A link to a missing file inside
    # the copy stays.
    # @return [Hash{String=>String}] the copy-relative path of each link
    #   removed, and where it led, as written
    def drop_links_out(destination)
      links_leading_out(destination).each_key { |relative| File.delete(at(destination, relative)) }
    end

    # @return [Hash{String=>String}] as {drop_links_out}
    def links_leading_out(tree)
      top = File.realpath(tree)
      links_in(top).select { |relative| leads_out?(File.join(top, relative), top) }
        .to_h { |relative| [relative, File.readlink(File.join(top, relative))] }
    end

    # The links of a checkout that a copy of it was made without, but for
    # those of its .git, which no copy has.
    # @return [Hash{String=>String}] as {drop_links_out}
    def links_missing(copy, checkout)
      links_in(checkout).reject { |relative| relative.b.split("/").first == ".git" || at(copy, relative).then { |path| File.symlink?(path) || File.exist?(path) } }
        .to_h { |relative| [relative, File.readlink(at(checkout, relative))] }
    end

    def links_in(tree)
      Walk.fetch(tree, :links) { Dir.glob("**/*", File::FNM_DOTMATCH, base: tree).select { |relative| File.symlink?(at(tree, relative)) } }
    end

    # Joined as bytes: a name need not be text, nor in the locale's encoding.
    def at(tree, relative) = File.join(tree.b, relative.b)

    # Judged as written first - with File.absolute_path, which keeps a ~ as
    # the name it is - then by its real path through every other link, which
    # File.realdirpath finds even when the final file does not exist yet: a
    # link can look inside as written (l/l/../../x with l -> .) and still
    # climb out. A link whose path cannot be resolved at all - a loop, a
    # missing directory, a file used as one - leads out, since nothing shows
    # where a write through it would land.
    def leads_out?(link, top)
      inside = ->(path) { path == top || path.start_with?("#{top}/") }
      target = File.readlink(link)
      return true unless inside.call(File.absolute_path(target, File.dirname(link)))
      return true if climbs_through_link?(target, File.dirname(link))

      !inside.call(File.realdirpath(link))
    rescue SystemCallError, ArgumentError, EncodingError
      true
    end

    # Removes every nested .git file - a worktree's or a submodule's pointer,
    # `gitdir: <path>` - from the copy. The top-level .git is never copied,
    # so each points either back into the original repository, where a git
    # command run by a check would commit, or nowhere.
    # @return [Array<String>] the copy-relative paths removed
    def drop_git_files(destination)
      Dir.glob("**/.git", File::FNM_DOTMATCH, base: destination)
        .select { |relative| File.file?(File.join(destination, relative)) && !File.symlink?(File.join(destination, relative)) }
        .each { |relative| File.delete(File.join(destination, relative)) }
    end

    # Whether the target, as written, climbs with `..` after passing through
    # a link. Where it lands then depends on what that link is, and a check
    # that replaces the link with a plain directory - an ordinary "reset
    # tmp/" step - would make a target judged inside climb out. Without such
    # a climb, plain directories cannot change where the path lands.
    def climbs_through_link?(target, from)
      through_link = false
      target.split("/").reject(&:empty?).inject(from) do |path, part|
        return true if part == ".." && through_link

        File.join(path, part).tap { |next_path| through_link ||= File.symlink?(next_path) }
      end
      false
    end

    # Rewrites each of Bundler's files in the copy without what
    # {BundlerConfig} leaves out.
    # @return [Array<String>] the copy-relative paths rewritten
    def filter_bundler_files(destination, app_config)
      configs = BundlerConfig.under(destination, app_config: app_config).map { |path| [path, :config] }
      caches = BundlerConfig.git_caches_under(destination).map { |path| [path, :git] }
      (configs + caches).uniq(&:first).filter_map do |path, kind|
        next unless filter_in_place(path, kind, destination)

        relative(path, destination)
      end
    end

    # Treats the copy of each config the environment names in the checkout,
    # and of what each of the checkout's own really is. A link that leaves
    # the checkout and comes back is not in the copy yet, so only the
    # checkout says which of its files Bundler writes a credential to.
    # @return [Array<String>] the copy-relative paths rewritten
    def filter_named_files(destination, root, env, app_config)
      own = {config: BundlerConfig.under(root, app_config: app_config), git: BundlerConfig.git_caches_under(root)}
      Confinement::Linux.located(env, origin: root).except(:credentials).merge(own) { |_, named, held| named + held }
        .flat_map { |kind, paths| copies(paths, destination, root).map { |path| [path, kind] } }.uniq
        .select { |path, kind| filter_in_place(path, kind, destination) }
        .map { |path, _| relative(path, destination) }
    end

    # Whether the file was rewritten. Where it is a link, what it leads to is
    # rewritten too. A place outside the copy is never read or written.
    def filter_in_place(path, kind, destination)
      target = File.realpath(path)
      return false unless File.file?(target) && in_copy?(path, destination) && in_copy?(target, destination)

      filtered = filtered_copy(path, kind)
      text = filtered ? filtered.text : ""
      link = File.symlink?(path)
      return false if filtered&.dropped&.zero? && !link && text == filtered.text

      replace(target, text, destination) if link
      replace(path, text, destination)
      true
    rescue Errno::ENOENT, Errno::ELOOP # a link that leads nowhere
      false
    end

    # A git cache's config loses its URLs' userinfo; a config file keeps its
    # settings, reading a relative local override from beside its .bundle.
    def filtered_copy(path, kind)
      return BundlerConfig::Filtered.new(Confinement::Linux::EMPTY_GEMRC, 1) if kind == :gemrc
      return BundlerConfig.read_git(path) if kind == :git

      BundlerConfig.read(path, root: File.dirname(path, 2))
    end

    # Names the files, never what was left out of them.
    def report_filtered(paths)
      return if paths.empty?

      Reanimator.logger.warn("Rewrote the disposable copy's #{names(paths)} without Bundler credentials or " \
        "unknown settings (a file too large or not text Bundler wrote is emptied)")
    end

    # A link left out changes what a check sees, so the run says so.
    def report_dropped(dropped)
      return if dropped.empty?

      Reanimator.logger.warn(
        "Left #{dropped.size} path(s) out of the disposable copy because they lead outside the repository " \
        "or cannot be placed: #{names(dropped)}"
      )
    end

    def report_left_out(paths, what)
      return if paths.empty?

      Reanimator.logger.warn("Left #{what} #{names(paths)} out of the disposable copy")
    end

    # File names are the repository's, and may hold escape sequences.
    def names(paths)
      paths.map { |path| path.dup.force_encoding(Encoding::UTF_8).scrub("?").gsub(/[[:cntrl:]]/, "?") }.uniq.join(", ")
    end
  end
end
