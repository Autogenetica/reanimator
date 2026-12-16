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
  # a list built in a way the parse cannot see, ships nothing from bin/, so
  # without exe/ the repository reads as a library - the cautious direction,
  # since ruby-cli only adds an optional check.
  module ShippedExecutables
    # Bundler-generated developer scripts, left out even when a gemspec builds
    # its list from all of bin/.
    DEVELOPER_SCRIPTS = %w[setup console].freeze
    # The calls that add to a gemspec's executables in place.
    APPENDS = %i[<< push concat append unshift].freeze
    # The compound assignments that add to them; `-=` and `&=` take away.
    ADDING_OPERATORS = %i[+ |].freeze

    module_function

    # @param repository [Repository]
    # @return [Array<String>] repository-relative paths, exe/ first, each
    #   group in name order
    def call(repository, declaration = declaration(repository))
      files(repository, "exe/*") + files(repository, "bin/*").select { |path| shipped?(path, declaration) }
    end

    # The executables fit to prove the gem boots by answering --help: exe/,
    # and from bin/ only those the gemspec names outright or that carry a
    # gem's own name. A file swept in by `Dir["bin/*"]` may be a test runner.
    # @return [Array<String>] those named after a gem first
    def bootable(repository)
      declaration = declaration(repository)
      gems = gem_names(repository)
      candidates = call(repository, declaration).select do |path|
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

    # What the root gemspecs whose bindir is bin/ say together: the
    # executable names they write as literals, and whether any builds its
    # list from bin/. A gemspec whose bindir is a literal elsewhere says
    # nothing about bin/, even beside one that does.
    def declaration(repository)
      readings = repository.glob("*.gemspec").sort.filter_map { |path| reading(repository, path) }.select { |r| bin?(r) }
      {
        names: readings.flat_map { |r| r[:names] }.uniq,
        from_bin: readings.any? { |r| r[:from_bin] },
        bin: readings.any?
      }
    end

    # Whether a gemspec's executables live in bin/: its bindir is the
    # default, computed, or a literal bin.
    def bin?(reading)
      bindirs = reading[:bindirs]
      bindirs.empty? || bindirs.any? { |dir| dir.nil? || dir.delete_prefix("./").delete_suffix("/") == "bin" }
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
      when Prism::CallOperatorWriteNode
        read_value(node.value, reading) if node.read_name == :executables && ADDING_OPERATORS.include?(node.binary_operator)
      when Prism::CallOrWriteNode, Prism::CallAndWriteNode
        read_value(node.value, reading) if node.read_name == :executables
      end
    end

    def values(call) = call.arguments&.arguments || []

    def executables?(node) = node.is_a?(Prism::CallNode) && node.name == :executables

    # What an executables value contributes: whether a string, command or
    # pattern anywhere in it reaches into bin/, and the names it writes as
    # literals at its top.
    def read_value(value, reading)
      reading[:from_bin] ||= ChildProcess.nodes(value).any? do |node|
        case node
        when Prism::StringNode, Prism::XStringNode, Prism::RegularExpressionNode then node.unescaped.include?("bin/")
        end
      end
      reading[:names].concat(names(value))
    end

    # The names a value is made of: a string, an array's strings, or the parts
    # of a sum. Never strings inside a call or a block - in `... - %w[console
    # setup]` or `.reject { ... %w[console] }` they are what is left out.
    def names(node)
      case node
      when Prism::StringNode then [node.unescaped]
      when Prism::ArrayNode then node.elements.flat_map { |element| names(element) }
      when Prism::CallNode
        if node.name == :+ then names(node.receiver) + values(node).flat_map { |part| names(part) }
        elsif node.name == :freeze && !node.arguments then names(node.receiver)
        else []
        end
      else []
      end
    end
  end
end
