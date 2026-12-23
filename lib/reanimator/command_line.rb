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
  #
  # A script that splits names on spaces (`ls | xargs`, `$(ls)`) makes words
  # of its own out of one name, which nothing here can tell from the user's.
  # An option stops the command if a name in the current directory holds it,
  # which catches most. The one that matters, the permission to run checks
  # unconfined, is not taken from there at all: it goes before the command,
  # and what a shell or a script makes of file names comes after it.
  module CommandLine
    # The command line cannot be told from file names, or cannot be read.
    class Unclear < Error; end

    # An option as it may be written: `--no-` and a value in one word are not
    # taken together, since Thor reads `--no-x=true` as yes.
    OPTION = /\A--(?<negated>(?:no|skip)[-_])?(?<name>[a-z]+(?:[-_][a-z]+)*)(?:=(?<value>.*))?\z/m

    BOOLEAN = {nil => "true", "true" => "true", "false" => "false"}.freeze

    # Before the command, and only so.
    PERMISSION = "--allow-unconfined"
    SPELLINGS = /\A--(?:(?:no|skip)[-_])?allow[-_]unconfined(?:=|\z)/

    module_function

    # @param given [Array<String>] the words after the program's name
    # @return [Array(Boolean, Array<String>)] whether they start with the
    #   permission, and the rest
    def permission(given)
      first = given.first.to_s
      raise Unclear, "#{Printable.text(first)} is no command." unless first.valid_encoding?

      return [false, given] unless first.match?(SPELLINGS)

      refuse_a_file(first)
      command = given[1].to_s
      if !first.match?(/\A--allow[-_]unconfined\z/) || command.start_with?("-")
        raise Unclear, "write #{PERMISSION} as it is, and the command right after it: reanimator #{PERMISSION} baseline --execute"
      end
      [true, given.drop(1)]
    end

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
      raise Unclear, "#{command} cannot take #{Printable.text(word)}, which is not text." unless word.valid_encoding?

      refuse_misplaced(command, word) if word.match?(SPELLINGS)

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
      raise Unclear, "#{Printable.text(word)} needs a value, on one line (as in --name=value, where it starts with a dash)." if text.nil? || text.empty? || text.include?("\n")

      text
    end

    def refuse_a_file(word)
      name = (word if File.exist?(word) || File.symlink?(word)) || Dir.children(".").find { |child| child.b.split.include?(word.b) }
      return unless name

      raise Unclear, "there is a file or directory here named #{Printable.text(name)}, so #{Printable.text(word)} may not be an option " \
        "you gave but a name your shell or script put there. Nothing was run. Start from another directory, and give the paths."
    rescue SystemCallError # a directory that cannot be listed
      nil
    end

    def refuse_misplaced(command, word)
      declined = word.match?(/\A--(?:no|skip)|=false\z/)
      raise Unclear, "#{PERMISSION} counts only before the command, where no file name can be taken for it. Nothing was run. " +
        (declined ? "Without it no check runs unconfined, so leave this out." : "Write: reanimator #{PERMISSION} #{Printable.text(command)} ...")
    end
  end
end
