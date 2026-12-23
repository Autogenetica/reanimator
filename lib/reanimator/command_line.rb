# frozen_string_literal: true

module Reanimator
  # Settles which words of a command line are options before Thor sees them.
  #
  # A shell puts the names in a directory in place of `*`, and a repository
  # chooses its names. Thor takes an option anywhere among the paths, on any
  # line of a word that holds several, and the word after an option for its
  # value, even past `--`, so a committed name could give the user's
  # permission for them. Here a word is an option only if it starts with a
  # dash. Each is given to Thor with its value attached, so that it looks for
  # none, and every other word is a path, after `--`.
  module CommandLine
    # The command line cannot be told from file names, or cannot be read.
    class Unclear < Error; end

    # An option as it may be written: `--no-` and a value in one word are not
    # taken together, since Thor reads `--no-x=true` as yes.
    OPTION = /\A--(?<negated>(?:no|skip)[-_])?(?<name>[a-z]+(?:[-_][a-z]+)*)(?:=(?<value>.*))?\z/m

    BOOLEAN = {nil => "true", "true" => "true", "false" => "false"}.freeze

    module_function

    # @param given [Array<String>] the words after the program's name
    # @param booleans [Array<String>] the options that are on or off, as Thor
    #   names them (`allow_unconfined`)
    # @param valued [Array<String>] those that take a value
    # @return [Array<String>] the same command, its options, `--`, its paths
    # @raise [Unclear]
    def separate(given, booleans:, valued:)
      command, *rest = given
      return given if command.nil? || command.start_with?("-") # Thor's own, such as --version

      options = []
      paths = []
      while (word = rest.shift)
        break paths.concat(rest) if word == "--"
        next paths << word if word == "-" || !word.start_with?("-")

        options << option(word, rest, booleans, valued, command)
      end
      [command, *options, *(paths.empty? ? [] : ["--", *paths])]
    end

    def option(word, rest, booleans, valued, command)
      refuse_a_file(word)
      said = OPTION.match(word)
      name = said && said[:name].tr("-", "_")
      if booleans.include?(name) && BOOLEAN.key?(said[:value]) && !(said[:negated] && said[:value])
        "#{switch(name)}=#{said[:negated] ? "false" : BOOLEAN[said[:value]]}"
      elsif valued.include?(name) && !said[:negated]
        "#{switch(name)}=#{value(said[:value] || following(rest), word)}"
      else
        raise Unclear, "#{command} cannot take #{Printable.text(word)}; see reanimator help #{Printable.text(command)}."
      end
    end

    def switch(name) = "--#{name.tr("_", "-")}"

    def following(rest) = (rest.shift unless rest.empty? || rest.first.start_with?("-"))

    def value(text, word)
      raise Unclear, "#{Printable.text(word)} needs a value, on one line." if text.nil? || text.empty? || text.include?("\n")

      text
    end

    def refuse_a_file(word)
      return unless File.exist?(word) || File.symlink?(word)

      raise Unclear, "there is a file or directory here named #{Printable.text(word)}, so that may not be an option you gave " \
        "but a name your shell put in place of *. Nothing was run. Write ./* instead of *, or start from another directory."
    end
  end
end
