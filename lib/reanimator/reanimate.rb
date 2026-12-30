# frozen_string_literal: true

require "tmpdir"

module Reanimator
  # The front door: `reanimate owner/repo` (ADR-015).
  module Reanimate
    USAGE = <<~TEXT
      Usage: reanimate owner/repo [--check]

        --check   also install it and run its tests, in containers that hold a
                  copy of it and nothing else of this machine (needs Docker)
    TEXT

    module_function

    def start(arguments)
      return ActionsSurface.print_report(USAGE) if arguments.intersect?(%w[--help -h])

      check = arguments.include?("--check")
      names = arguments - ["--check"]
      raise RepositoryError, USAGE.lines.first.strip unless names.size == 1

      look = FirstLook.new(GitHubRepository.find(names.first))
      show(Reports::FirstLook.new(look))
      show(Reports::Revival.new(*revive(look))) if check
    rescue Error => e
      ActionsSurface.print_report(Printable.line("reanimate: #{e.message}"), out: $stderr)
      exit 1
    end

    def show(report) = ActionsSurface.print_report("\n#{report.render}\n")

    # @return [Array(Ecosystem, Revival)]
    def revive(look)
      ecosystem = look.ecosystems.first or raise RepositoryError, "no language Reanimator knows yet was found in its root folder."
      raise RepositoryError, "it has no tests to run. Writing some comes first, and is not built yet." if look.suite? == false

      Dir.mktmpdir("reanimate-") do |place|
        source = look.repository.fetch(File.join(File.realpath(place), "source"))
        ActionsSurface.print_report("Installing it and running its tests, in a container. This can take minutes.")
        [ecosystem, Revival.new(Workbench.new(source, ecosystem: ecosystem, test: suite_command(source, ecosystem)), ecosystem).run]
      end
    end

    # The command the project itself uses, where Reanimator can find it.
    def suite_command(source, ecosystem)
      return ecosystem.test unless ecosystem.key == :ruby

      Discovery.new(Repository.at(source)).run.discovered_commands[:tests] || ecosystem.test
    end
  end
end
