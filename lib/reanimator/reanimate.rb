# frozen_string_literal: true

module Reanimator
  # The front door: `reanimate owner/repo` (ADR-015).
  module Reanimate
    USAGE = "Usage: reanimate owner/repo"

    module_function

    def start(arguments)
      return ActionsSurface.print_report(USAGE) if arguments == ["--help"] || arguments == ["-h"]
      raise RepositoryError, USAGE unless arguments.size == 1

      ActionsSurface.print_report(Reports::FirstLook.new(FirstLook.new(GitHubRepository.find(arguments.first))).render)
    rescue Error => e
      ActionsSurface.print_report(Printable.line("reanimate: #{e.message}"), out: $stderr)
      exit 1
    end
  end
end
