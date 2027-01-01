# frozen_string_literal: true

require "digest"

module Reanimator
  # The difference between a project as it was fetched and as it would be
  # proposed, found by comparing the two trees. What is proposed, shown and
  # kept all comes from that one list; no text is parsed to get it.
  class ProjectPatch
    # was, now - the file's bytes, nil where there is none
    Change = Struct.new(:path, :was, :now)

    attr_reader :changes

    def initialize(before, after)
      @before, @after = [before, after].map { |root| ProjectFiles.new(root) }
      @changes = (@before.all | @after.all).sort.filter_map { |path| change(path) }
    end

    def empty? = changes.empty?

    def paths = changes.map(&:path)

    # @return [Array<Array(String, Integer, Integer)>] path, lines added, lines removed
    def files = changes.map { |change| [change.path, *counted(change)] }

    # As git writes it, to be read by a person.
    # @param except [Array<String>] paths to leave to a line of their own
    def text(except: [])
      changes.map { |change| except.include?(change.path) ? "#{change.path}: +#{counted(change).join(" -")}, made by a tool\n" : written(change) }.join("\n")
    end

    private

    def change(path)
      entries = [@before, @after].map { |tree| File.lstat(File.join(tree.root, path)) if tree.taken?(path) }
      return if entries.all? { |entry| entry&.symlink? } && [@before, @after].map { |tree| File.readlink(File.join(tree.root, path)) }.uniq.one?

      unless entries.compact.all?(&:file?) && ProjectFiles.name?(path) && entries.compact.map { |entry| entry.mode & 0o111 }.uniq.size == 1
        raise RepositoryError, "#{path.inspect} changed in a way that cannot be proposed: it is, or was, a link or a program."
      end

      was, now = [@before, @after].map { |tree| tree.read(path) }
      raise RepositoryError, "#{path.inspect} is too large to compare." if (entries[0] && was.nil?) || (entries[1] && now.nil?)

      Change.new(path, was, now) unless was == now
    end

    def counted(change)
      lines = body(change).lines
      [lines.count { |line| line.start_with?("+") }, lines.count { |line| line.start_with?("-") }]
    end

    def body(change)
      git = Git.executable(Dir.pwd) or raise RepositoryError, "git was not found."
      Dir.mktmpdir("reanimate-diff-") do |place|
        names = {"was" => change.was, "now" => change.now}.map { |name, content| File.join(place, name).tap { |file| File.binwrite(file, content.to_s) } }
        shown = Tool.run(git, *Git::SAFE_CONFIG, "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color", "--", *names, chdir: place)
        raise RepositoryError, "the change to #{change.path} could not be shown." unless shown.code == 1

        shown.out[/^@@.*/m] || "(not text: #{change.was.to_s.bytesize} bytes before, #{change.now.to_s.bytesize} after)\n"
      end
    end

    def written(change)
      before, after = [[change.was, "a"], [change.now, "b"]].map { |content, side| content ? "#{side}/#{change.path}" : "(nothing)" }
      "--- #{before}
+++ #{after}
#{body(change)}"
    end
  end
end
