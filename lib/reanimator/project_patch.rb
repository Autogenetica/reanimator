# frozen_string_literal: true

require "fileutils"

module Reanimator
  # The difference between a project as it was fetched and as it would be
  # proposed, found by comparing the two trees. What is proposed, shown and
  # kept all comes from that one list; no text is parsed to get it.
  class ProjectPatch
    # was, now - the file's bytes, nil where there is none
    Change = Data.define(:path, :was, :now)

    attr_reader :changes

    def initialize(before, after)
      @before, @after = [before, after].map { |root| ProjectFiles.new(root) }
      @changes = (@before.all | @after.all).sort.filter_map { |path| change(path) }
    end

    def empty? = changes.empty?

    def paths = changes.map(&:path)

    # @return [Array<Array(String, Integer, Integer)>] path, lines added, lines removed
    def files = changes.map { |change| [change.path, *counted(change)] }

    # As git writes it, to be read by a person, with what could not be seen
    # written out.
    # @param except [Array<String>] paths to leave to a line of their own
    def text(except: [])
      brief, full = changes.partition { |change| except.include?(change.path) }
      [*brief.map { |change| "#{change.path}: +#{counted(change).join(" -")}, made by a tool\n" }, (Printable.visible(diff(full, "--text")) if full.any?)].compact.join("\n")
    end

    # All of it, for `git apply`.
    def for_git = diff(changes, "--binary")

    private

    def change(path)
      entries = [@before, @after].map { |tree| File.lstat(File.join(tree.root, path)) if tree.taken?(path) }
      return if same?(path, entries)

      unless entries.compact.all? { |entry| entry.file? && (entry.mode & 0o111).zero? } && ProjectFiles.name?(path)
        raise RepositoryError, "the change to #{path.inspect} cannot be proposed: it is, or was, a link or a program, or its name cannot be written down."
      end

      was, now = [@before, @after].map { |tree| tree.read(path) }
      raise RepositoryError, "#{path.inspect} is too large to propose." if (entries[0] && was.nil?) || (entries[1] && now.nil?)

      Change.new(path, was, now)
    end

    def same?(path, entries)
      places = [@before, @after].map { |tree| File.join(tree.root, path) }
      return places.map { |place| File.readlink(place) }.uniq.one? if entries.all? { |entry| entry&.symlink? }

      entries.all? { |entry| entry&.file? } && entries.map { |entry| [entry.size, entry.mode & 0o111] }.uniq.one? && FileUtils.compare_file(*places)
    end

    def counted(change)
      lines = body(change).lines
      [lines.count { |line| line.start_with?("+") }, lines.count { |line| line.start_with?("-") }]
    end

    def body(change)
      written([change.with(path: "file")]) { |place| git_diff(place, "--text")[/^@@.*/m].to_s }
    end

    def diff(changes, *options) = written(changes) { |place| git_diff(place, *options) }

    # The changed files of both sides, in `a` and in `b`.
    def written(changes)
      Dir.mktmpdir("reanimate-diff-") do |place|
        before, after = %w[a b].map { |side| ProjectFiles.new(File.join(place, side).tap { |root| Dir.mkdir(root) }) }
        changes.each do |change|
          before.write(change.path, change.was) if change.was
          after.write(change.path, change.now) if change.now
        end
        yield place
      end
    end

    def git_diff(place, *options)
      git = Git.executable(Dir.pwd) or raise RepositoryError, "git was not found."
      shown = Tool.run(git, *Git::SAFE_CONFIG, "-c", "core.quotePath=false", "diff", "--no-index", "--no-prefix", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color", *options, "--", "a", "b", chdir: place, env: Git::ALONE)
      raise RepositoryError, "the change could not be shown." unless [0, 1].include?(shown.code)

      shown.out
    end
  end
end
