# frozen_string_literal: true

require "prism"

module Reanimator
  # The command-line executables a gem ships, as opposed to the scripts its
  # developers keep beside them. Profile inference and the boot check both
  # ask here, so a repository cannot be a CLI to one and a library to the
  # other.
  #
  # exe/ is bundler's convention for shipped executables, so everything in it
  # counts. bin/ is also where bundler puts setup and console, and where
  # projects keep test runners, Rails binstubs and benchmarks, so a file there
  # counts only when a root gemspec's `executables` names it, or builds the
  # list from bin/ itself (`Dir["bin/*"]`, `git ls-files -- bin/*`), and its
  # `bindir` is not set to somewhere else. The gemspec is parsed with Prism in
  # a child process, never run (ADR-011). A gemspec that cannot be parsed, or
  # a list built in a way the parse cannot see, names nothing, and the
  # repository reads as a library - the cautious direction, since ruby-cli
  # only adds an optional check.
  module ShippedExecutables
    # Bundler-generated developer scripts, left out even when a gemspec builds
    # its list from all of bin/.
    DEVELOPER_SCRIPTS = %w[setup console].freeze
    # The ways a gemspec adds to its executables besides assigning them.
    APPENDS = %i[<< push concat append unshift +].freeze

    module_function

    # @param repository [Repository]
    # @return [Array<String>] repository-relative paths, exe/ first, each
    #   group in name order
    def call(repository)
      declaration = declaration(repository)
      files(repository, "exe/*") + files(repository, "bin/*").select { |path| shipped?(path, declaration) }
    end

    # The executables fit to prove the gem boots by answering --help: exe/,
    # and from bin/ only those the gemspec names outright or that carry a
    # gem's own name. A file swept in by `Dir["bin/*"]` may be a test runner.
    # @return [Array<String>] those named after a gem first
    def bootable(repository)
      declaration = declaration(repository)
      gems = gem_names(repository)
      candidates = call(repository).select do |path|
        name = File.basename(path)
        path.start_with?("exe/") || declaration[:names].include?(name) || gems.include?(name)
      end
      candidates.partition { |path| gems.include?(File.basename(path)) }.flatten
    end

    def shipped?(path, declaration)
      return false unless declaration[:bin]

      name = File.basename(path)
      declaration[:names].include?(name) || (declaration[:from_bin] && !DEVELOPER_SCRIPTS.include?(name))
    end

    # Plain files only: not directories, and not dotfiles such as .gitkeep.
    def files(repository, pattern)
      repository.glob(pattern).sort.select do |path|
        !File.basename(path).start_with?(".") && File.file?(repository.absolute(path))
      end
    end

    def gem_names(repository)
      repository.glob("*.gemspec").map { |path| File.basename(path, ".gemspec") }
    end

    # What the root gemspecs say together: the executable names they write
    # as literals, whether any builds its list from bin/, and whether bin/ is
    # their bindir (the default, or not set to a literal elsewhere).
    def declaration(repository)
      readings = repository.glob("*.gemspec").sort.filter_map { |path| reading(repository, path) }
      bindirs = readings.flat_map { |r| r[:bindirs] }
      {
        names: readings.flat_map { |r| r[:names] }.uniq,
        from_bin: readings.any? { |r| r[:from_bin] },
        bin: bindirs.empty? || bindirs.any? { |dir| dir.nil? || dir.delete_suffix("/") == "bin" }
      }
    end

    # One gemspec's reading, parsed in a child so that nothing it holds can
    # crash or hang the run; nil when it cannot be read.
    def reading(repository, path)
      source = repository.read(path)
      return unless source && source.bytesize <= FloorReader::MAX_BYTES
      return parse(source) unless Process.respond_to?(:fork)

      ChildProcess.result(seconds: FloorReader::PARSE_SECONDS) { parse(source) }
    rescue Errno::EAGAIN, Errno::EMFILE, Errno::ENOMEM # no child to be had: parse here instead
      parse(source)
    end

    def parse(source)
      parsed = Prism.parse(source)
      return if parsed.failure?

      reading = {names: [], from_bin: false, bindirs: []}
      ChildProcess.nodes(parsed.value).each { |node| visit(node, reading) }
      reading
    rescue SystemStackError
      nil
    end

    def visit(node, reading)
      case node
      when Prism::CallNode
        if node.name == :executables= || (APPENDS.include?(node.name) && executables?(node.receiver))
          values(node).each { |value| read_value(value, reading) }
        elsif node.name == :bindir=
          value = values(node).first
          reading[:bindirs] << (value.is_a?(Prism::StringNode) ? value.unescaped : nil)
        end
      when Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode
        read_value(node.value, reading) if node.read_name == :executables
      end
    end

    def values(call) = call.arguments&.arguments || []

    def executables?(node) = node.is_a?(Prism::CallNode) && node.name == :executables && !node.arguments

    # The names written as literals in an executables value, and whether a
    # string, command or pattern in it reaches into bin/.
    def read_value(value, reading)
      ChildProcess.nodes(value).each do |node|
        text = case node
        when Prism::StringNode, Prism::XStringNode, Prism::RegularExpressionNode then node.unescaped
        end
        next unless text

        if text.include?("bin/")
          reading[:from_bin] = true
        elsif node.is_a?(Prism::StringNode) # a pattern or a command names no file
          reading[:names] << text
        end
      end
    end
  end
end
