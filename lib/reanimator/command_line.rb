# frozen_string_literal: true

module Reanimator
  # Settles which words of a command line are options before Thor sees them.
  #
  # A shell puts the names in a directory in place of `*`, and a repository
  # chooses its names. Thor takes an option anywhere among the paths, on any
  # line of a word that holds several, and takes a `true` after it for its
  # value, so a committed name could give the user's permission for them. Here
  # a word is an option only if it starts with a dash, and every other is a
  # path, given to Thor after `--`, where it reads none as an option.
  module CommandLine
    # The command line cannot be told from file names, or says two things.
    class Unclear < Error; end

    # `--no-x=true` would be read as yes.
    NEGATED_VALUE = /\A--(?:no|skip)[-_][^=]*=/

    module_function

    # @param given [Array<String>] the words after the program's name
    # @param valued [Array<String>] the options that take a value, as Thor
    #   names them (`task_class`)
    # @return [Array<String>] the same command, its options, `--`, its paths
    # @raise [Unclear]
    def separate(given, valued:)
      command, *rest = given
      return given if command.nil? || command.start_with?("-") # Thor's own, such as --version

      options = []
      paths = []
      while (word = rest.shift)
        break paths.concat(rest) if word == "--"
        next paths << word if word == "-" || !word.start_with?("-")

        options << option(word)
        options << value(rest.shift) if valued.include?(word.delete_prefix("--").tr("-", "_")) && !rest.empty? && !rest.first.start_with?("-")
      end
      [command, *options, *(paths.empty? ? [] : ["--", *paths])]
    end

    def option(word)
      if File.exist?(word) || File.symlink?(word)
        raise Unclear, "there is a file or directory here named #{Printable.text(word)}, so that may not be an option you gave " \
          "but a name your shell put in place of *. Nothing was run. Write ./* instead of *, or start from another directory."
      end
      raise Unclear, "#{Printable.text(word)} says both no and a value; leave out one of them." if word.match?(NEGATED_VALUE)

      value(word)
    end

    def value(word)
      raise Unclear, "an option cannot hold a line break: #{Printable.text(word)}" if word.include?("\n")

      word
    end
  end
end
