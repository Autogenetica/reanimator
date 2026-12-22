# frozen_string_literal: true

module Reanimator
  # Moves paths that name a place in a checkout to the same place in the
  # disposable copy made from it (ADR-010 item 21). The checkout is hidden
  # from a confined check, and the copy holds the same files, so what pointed
  # into the one - a Bundler config's `path`, direnv's GEM_HOME - must point
  # into the other. A path that lies elsewhere is left as it was.
  class Relocation
    # Variables that hold several paths, and those that hold options with
    # paths in them (`-I/dir`, `-r/file`).
    LISTS = %w[PATH GEM_PATH RUBYLIB].freeze
    OPTIONS = %w[RUBYOPT].freeze

    # @param from [String] the checkout
    # @param to [String] the copy
    def initialize(from:, to:)
      @roots = [File.expand_path(from), real(from)].compact.uniq
      @to = to
    end

    # The path moved, or as given when it is relative or lies elsewhere. The
    # checkout is known by its name as given and by its real one; a path that
    # reaches it through some other link is resolved as far as it exists.
    def path(given)
      return given unless given.start_with?("/")

      expanded = File.expand_path(given)
      inside(expanded) || inside(resolved(expanded)) || given
    end

    # The environment with every path into the checkout moved.
    # @param env [Hash{String=>String}]
    # @return [Hash{String=>String}]
    def environment(env) = env.to_h { |name, value| [name, value && variable(name, value)] }

    private

    def variable(name, value)
      return value.split(File::PATH_SEPARATOR, -1).map { |entry| path(entry) }.join(File::PATH_SEPARATOR) if LISTS.include?(name)
      return value.gsub(%r{(?<=\A|\s)(-[Ir]\s*)?(/\S+)}) { "#{$1}#{path($2)}" } if OPTIONS.include?(name)

      path(value)
    end

    def inside(path)
      root = @roots.find { |dir| path == dir || path.start_with?("#{dir}/") }
      root && "#{@to}#{path.delete_prefix(root)}"
    end

    # The real path of the part that exists, with the rest as written.
    def resolved(path)
      missing = []
      until (found = real(path))
        path, name = File.split(path)
        missing.unshift(name)
      end
      File.join(found, *missing)
    end

    def real(path)
      File.realpath(path)
    rescue SystemCallError
      nil
    end
  end
end
