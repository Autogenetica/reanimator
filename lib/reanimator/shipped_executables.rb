# frozen_string_literal: true

module Reanimator
  # The command-line executables a gem ships, as opposed to the scripts its
  # developers keep beside them. Profile inference and the boot check both
  # ask here, so a repository cannot be a CLI to one and a library to the
  # other.
  #
  # exe/ is bundler's convention for shipped executables, so everything in it
  # counts. bin/ is also where bundler puts setup and console, and where
  # projects keep test runners, Rails binstubs and benchmarks, so a file there
  # counts only when the gemspec's `executables` names it, or builds the list
  # from bin/ itself (`git ls-files -- bin/*`). The gemspec is read as text,
  # never run (ADR-011); a list built some other way names nothing here, which
  # reads as a library - the cautious direction, since ruby-cli only adds an
  # optional check.
  module ShippedExecutables
    # Bundler-generated developer scripts, left out even when a gemspec builds
    # its list from all of bin/.
    DEVELOPER_SCRIPTS = %w[setup console].freeze

    module_function

    # @param repository [Repository]
    # @return [Array<String>] repository-relative paths, exe/ first, each
    #   group in name order
    def call(repository)
      in_exe(repository) + in_bin(repository)
    end

    def in_exe(repository) = files(repository, "exe/*")

    def in_bin(repository)
      declared = declaration(repository)
      return [] unless declared

      files(repository, "bin/*").select do |path|
        name = File.basename(path)
        if declared.match?(%r{\bbin/})
          !DEVELOPER_SCRIPTS.include?(name)
        else
          declared.match?(/(?<![\w-])#{Regexp.escape(name)}(?![\w-])/)
        end
      end
    end

    # Plain files only: not directories, and not dotfiles such as .gitkeep.
    def files(repository, pattern)
      repository.glob(pattern).sort.select do |path|
        !File.basename(path).start_with?(".") && File.file?(repository.absolute(path))
      end
    end

    # The text of every `executables =` assignment in the root gemspecs,
    # continued over following lines while a bracket is left open, as a
    # multi-line %w[...] does.
    def declaration(repository)
      text = repository.glob("*.gemspec").filter_map { |path| repository.read(path) }.join("\n")
      lines = text.scrub.lines
      found = lines.each_index.select { |i| lines[i].match?(/\.executables\s*=/) }.map do |start|
        statement = lines[start]
        statement += lines[start += 1].to_s while unbalanced?(statement) && start + 1 < lines.size
        statement
      end
      found.join("\n") unless found.empty?
    end

    def unbalanced?(statement) = statement.count("[(") > statement.count("])")
  end
end
