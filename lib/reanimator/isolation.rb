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
    # Bundler would follow it, and what it linked to is filtered too. One that cannot be read safely - too large,
    # or holding a NUL byte - is emptied.
    # @param app_config [String, nil] BUNDLE_APP_CONFIG, from Reanimator's own
    #   environment
    #
    # A path setting in a copied config that names a place in the checkout
    # (setup-ruby's `bundle config set --local path $PWD/vendor/bundle`)
    # names the same place in the copy, which holds the gems too: the
    # checkout is hidden from a confined check, and nothing of it is bound
    # back ({Relocation}).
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
    # The tools on PATH that live in the checkout (a Python venv's, rbenv's
    # shims) go on working from the copy: see {keep_tools}.
    #
    # The order matters. Links out go first, so nothing after them can be led
    # out of the copy; links to tools outside are made last, so nothing
    # rewrites what they lead to. And every change is made by {remove} or
    # {replace}, which refuse a place outside the copy: what is changed here
    # is named by the repository, and runs before any confinement.
    # @param env [Hash] Reanimator's own environment
    # @param secrets [Secrets]
    def copy(root, env: CheckEnvironment.base, app_config: env["BUNDLE_APP_CONFIG"], secrets: Secrets.none)
      root = File.expand_path(root)
      destination = Dir.mktmpdir("reanimator-iso", temporary_directory(root))
      begin
        Dir.children(root).each do |child|
          next if child == ".git"

          FileUtils.cp_r(File.join(root, child), File.join(destination, child), dereference_root: false)
        end
        dropped = drop_links_out(destination) + drop_git_files(destination)
        report_left_out(leave_out_secrets(destination, root, secrets, env), "the declared secret(s)")
        report_left_out(leave_out_credentials(destination, root, env), "the credential file(s)")
        report_filtered(filter_bundler_files(destination, app_config, origin: root) + filter_named_files(destination, root, env))
        report_dropped(dropped - keep_tools(destination, root, env))
      rescue Exception # standard:disable Lint/RescueException - nothing may leave the copy behind
        FileUtils.remove_entry(destination, true)
        raise
      end

      return destination unless block_given?

      begin
        yield destination
      ensure
        FileUtils.remove_entry(destination, true)
      end
    end

    # Never inside the checkout, where the copy would be copied into itself.
    def temporary_directory(root)
      Dir.tmpdir.then { |dir| Git.within?(File.realpath(dir), File.realpath(root)) ? "/tmp" : dir }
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
      home = env["HOME"] || Confinement::Linux.homes(env).first
      leave_out(secrets.expanded_paths(home), destination, root)
    end

    # Removes the copy of each credential file the environment names in the
    # checkout.
    # @return [Array<String>] the copy-relative paths removed
    def leave_out_credentials(destination, root, env)
      leave_out(Confinement::Linux.located(env, origin: root)[:credentials], destination, root)
    end

    def leave_out(paths, destination, root)
      copies(paths, destination, root).each { |path| remove(path, destination) }
        .map { |path| relative(path, destination) }
    end

    # Where the copy holds each of these places of the checkout, for those it
    # does. One that leads out of the checkout moves to nowhere in the copy:
    # its path says so, and so must its real directory. Two answers, since
    # what is listed here is removed or rewritten.
    def copies(paths, destination, root)
      moved = Relocation.new(from: root, to: destination)
      paths.map { |path| moved.path(path) }.uniq
        .select { |path| path.b.start_with?("#{destination}/".b) && (File.exist?(path) || File.symlink?(path)) && in_copy?(path, destination) }
    end

    def relative(path, destination) = path.b.delete_prefix("#{destination}/".b).force_encoding(path.encoding)

    # Makes the checkout's tool directories work from the copy, where the
    # check finds them: those on PATH, and each Python venv's. A program
    # linked from outside (a venv's python) is linked again, by its real
    # path, though other links out are left out: it is only run. A script's
    # `#!` that names the checkout names the copy, and so do the paths in the
    # body of a venv's scripts or a version manager's shims, which are
    # written to record where they are installed. Any other script is the
    # repository's own code, and its body is left alone.
    # @return [Array<String>] the copy-relative paths linked again
    def keep_tools(destination, root, env)
      moved = Relocation.new(from: root, to: destination)
      venvs = venv_directories(destination)
      on_path = CheckEnvironment.entries(env["PATH"]).map { |dir| [dir, moved.path(dir)] }
      (on_path + venvs.map { |copied| [File.join(root, relative(copied, destination)), copied] }).uniq(&:last).flat_map do |dir, copied|
        next [] unless File.directory?(dir) && File.directory?(copied) && in_copy?(File.join(copied, "x"), destination)

        installed = venvs.include?(copied) || File.basename(copied) == "shims"
        Dir.children(dir).select { |name| keep_tool(File.join(dir, name), File.join(copied, name), moved, destination, installed) }
          .map { |name| relative(File.join(copied, name), destination) }
      end
    end

    def venv_directories(destination)
      Dir.glob("**/pyvenv.cfg", File::FNM_DOTMATCH, base: destination).map { |path| File.join(destination, File.dirname(path), "bin") }
    end

    # @return [Boolean] whether the tool was linked again
    def keep_tool(original, copy, moved, destination, installed)
      if File.symlink?(original) && !File.symlink?(copy) && !File.exist?(copy)
        program = File.realpath(original)
        return false unless File.file?(program) && File.executable?(program)

        File.symlink(moved.path(program), copy)
        return true
      end
      relocate_script(copy, moved, destination, installed) if File.file?(copy) && !File.symlink?(copy)
      false
    rescue SystemCallError # a link that leads nowhere
      false
    end

    def relocate_script(path, moved, destination, installed)
      text = File.binread(path, BundlerConfig::MAX_BYTES + 1).to_s
      return unless text.start_with?("#!") && text.bytesize <= BundlerConfig::MAX_BYTES

      changed = moved.script(text, body: installed)
      replace(path, changed, destination) unless changed == text
    end

    # Removes every link in the copy that leads out of it: an absolute
    # target, a relative one that climbs past the root, or one whose real
    # path - through other links - lies outside, or cannot be found. Every
    # link is judged before any is removed. A link to a missing file inside
    # the copy stays.
    # @return [Array<String>] the copy-relative paths of the links removed
    def drop_links_out(destination)
      top = File.realpath(destination)
      links = Dir.glob("**/*", File::FNM_DOTMATCH, base: top).select { |relative| File.symlink?(File.join(top, relative)) }
      links.select { |relative| leads_out?(File.join(top, relative), top) }
        .each { |relative| File.delete(File.join(top, relative)) }
    end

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
    def filter_bundler_files(destination, app_config, origin: nil)
      configs = BundlerConfig.under(destination, app_config: app_config).map { |path| [path, :config] }
      caches = BundlerConfig.git_caches_under(destination).map { |path| [path, :git] }
      (configs + caches).uniq(&:first).filter_map do |path, kind|
        next unless filter_in_place(path, kind, destination, origin)

        relative(path, destination)
      end
    end

    # Treats the copy of each config the environment names in the checkout.
    # @return [Array<String>] the copy-relative paths rewritten
    def filter_named_files(destination, root, env)
      Confinement::Linux.located(env, origin: root).except(:credentials)
        .flat_map { |kind, paths| copies(paths, destination, root).map { |path| [path, kind] } }.uniq
        .select { |path, kind| filter_in_place(path, kind, destination, root) }
        .map { |path, _| relative(path, destination) }
    end

    # Whether the file was rewritten. Where it is a link, what it leads to is
    # rewritten too. A place outside the copy is never read or written.
    def filter_in_place(path, kind, destination, origin)
      target = File.realpath(path)
      return false unless File.file?(target) && in_copy?(path, destination) && in_copy?(target, destination)

      filtered = filtered_copy(path, kind)
      text = filtered ? filtered.text : ""
      text = BundlerConfig.relocate(text, from: origin, to: destination) if origin && kind == :config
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
        "unknown settings, and with paths into the checkout naming the copy (a file too large or not text Bundler " \
        "wrote is emptied)")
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
    def names(paths) = paths.uniq.map { |path| path.scrub.gsub(/[[:cntrl:]]/, "?") }.join(", ")
  end
end
