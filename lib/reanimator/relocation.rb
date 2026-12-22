# frozen_string_literal: true

module Reanimator
  # Moves paths that name a place in a checkout to the same place in the
  # disposable copy made from it (ADR-010 item 21). The checkout is hidden
  # from a confined check, and the copy holds the same files, so what pointed
  # into the one - a Bundler config's `path`, direnv's GEM_HOME - must point
  # into the other. A path that lies elsewhere is left as it was.
  class Relocation
    # Variables that hold several paths, and those that hold options with
    # paths in them (`-I/dir:/other`, `-r/file`, `--require=/file`).
    LISTS = %w[PATH GEM_PATH RUBYLIB].freeze
    OPTIONS = %w[RUBYOPT].freeze

    # The longest path the kernel takes (PATH_MAX).
    MAX_PATH = 4096

    # @param from [String] the checkout
    # @param to [String] the copy
    def initialize(from:, to:)
      @roots = [File.expand_path(from), real(from)].compact.uniq.map(&:b)
      @to = to.b
    end

    # Where a path leads once the check runs in the copy: a place in the
    # checkout moves with it, and one the checkout only links to (a shared
    # `vendor/bundle`) is named by its real path, since the link is left out
    # of the copy. A relative path, or one that lies elsewhere, is as given.
    # Compared as bytes, since a path need not be text.
    def path(given)
      return given unless given.b.start_with?("/") && given.bytesize <= MAX_PATH

      expanded = File.expand_path(given.b)
      found = resolved(expanded)
      (inside(found) || (inside(expanded) && found) || given).dup.force_encoding(given.encoding)
    end

    # The environment with every path into the checkout moved.
    # @param env [Hash{String=>String}]
    # @return [Hash{String=>String}]
    def environment(env) = env.to_h { |name, value| [name, value && variable(name, value)] }

    # A script's text with its `#!` naming the copy where it named the
    # checkout and, when the body is to be moved too, each path there that
    # begins a word. Anything less certain - `"$ROOT"/app`, `#{root}/app`,
    # where /app only ends a longer path - is left as it is: the checkout may
    # be somewhere as short as /app.
    # @param text [String] bytes
    def script(text, body:)
      line, rest = text.b.split("\n", 2)
      moved = line.sub(/\A(#![ \t]*(?:\/usr\/bin\/env[ \t]+)?)(\S+)/n) { "#{$1}#{as_written($2)}" }
      [moved, *(body ? words(rest.to_s) : rest)].join("\n").then { |out| rest ? out : moved }
    end

    private

    # A `#!` names its interpreter by where it stands, not by what that links
    # to: a venv's python knows its venv by it.
    def as_written(given) = (given.start_with?("/") && inside(File.expand_path(given))) || path(given)

    def words(text)
      @roots.sort_by { |root| -root.bytesize }.reduce(text) do |moved, root|
        moved.gsub(/(^|[\s=:(,\[])(["'`]?)#{Regexp.escape(root)}(?=[\/"'`\s:;,)]|\z)/n) { "#{$1}#{$2}#{@to}" }
      end
    end

    def variable(name, value)
      return list(value) if LISTS.include?(name)
      return value.b.gsub(/(?<=\A|\s)(-[Ir]\s*|--require=)?([^\s-]\S*)/n) { "#{$1}#{list($2)}" }.force_encoding(value.encoding) if OPTIONS.include?(name)

      path(value)
    end

    def list(value)
      value.b.split(File::PATH_SEPARATOR, -1).map { |entry| path(entry) }.join(File::PATH_SEPARATOR).force_encoding(value.encoding)
    end

    def inside(path)
      root = @roots.find { |dir| path == dir || path.start_with?("#{dir}/".b) }
      root && "#{@to}#{path.delete_prefix(root)}".b
    end

    # The real path of the part that exists, with the rest as written.
    def resolved(path)
      missing = []
      until (found = real(path))
        path, name = File.split(path)
        missing.unshift(name)
      end
      File.join(found.b, *missing.map(&:b))
    end

    def real(path)
      File.realpath(path)
    rescue SystemCallError
      nil
    end
  end
end
