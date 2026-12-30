# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Reanimator
  # The front door: `reanimate owner/repo` (ADR-015).
  module Reanimate
    USAGE = <<~TEXT
      Usage: reanimate owner/repo [--check | --mend [--agent claude|codex]]

        --check   also install it and run its tests, in containers that hold a
                  copy of it and nothing else of this machine (needs Docker)
        --mend    also bring it back if it does not work, with your own agent's
                  judgement where updating its dependencies is not enough, and
                  save the change as a patch; nothing is sent anywhere
    TEXT

    module_function

    def start(arguments)
      return ActionsSurface.print_report(USAGE) if arguments.intersect?(%w[--help -h])

      name, options = read(arguments)
      look = FirstLook.at(GitHubRepository.find(name))
      show(Reports::FirstLook.new(look))
      bring_back(look, options) if options[:check] || options[:mend]
    rescue Error => e
      ActionsSurface.print_report(Printable.line("reanimate: #{e.message}"), out: $stderr)
      exit 1
    end

    # @return [Array(String, Hash)]
    def read(arguments)
      rest = arguments.dup
      options = {check: !rest.delete("--check").nil?, mend: !rest.delete("--mend").nil?}
      if (at = rest.index("--agent"))
        _, options[:agent] = rest.slice!(at, 2)
      end
      agent_fits = !options.key?(:agent) || (options[:agent] && options[:mend])
      raise RepositoryError, USAGE.lines.first.strip if rest.size != 1 || !agent_fits

      [rest.first, options]
    end

    def show(report) = say("\n#{report.render}\n")

    def say(text) = ActionsSurface.print_report(text)

    def bring_back(look, options)
      ecosystem = look.ecosystems.first or raise RepositoryError, "no language Reanimator knows yet was found in its root folder."
      raise RepositoryError, "it has no tests to run. Writing some comes first, and is not built yet." if look.suite? == false

      # Asked for before the long part, so that a missing one costs nothing.
      agent = (options[:agent] ? TextAgent.named(options[:agent]) : TextAgent.any) if options[:mend]
      Dir.mktmpdir("reanimate-") do |place|
        source = look.repository.fetch(File.join(File.realpath(place), "source"))
        test = suite_command(source, ecosystem)
        say("Installing it and running its tests, in a container. This can take minutes.")
        revival = Revival.new(Workbench.new(source, ecosystem: ecosystem, test: test), ecosystem).run
        show(Reports::Revival.new(ecosystem, revival))
        mend(look.repository, source, ecosystem, test, revival, agent) if options[:mend] && revival.verdict != :works
      end
    end

    def mend(repository, source, ecosystem, test, revival, agent)
      draft = File.join(File.dirname(source), "draft")
      FileUtils.cp_r(source, draft)
      revival.lockfiles.each { |file, content| File.binwrite(File.join(draft, file), content) }
      mending = Mending.new(agent, draft: draft, ecosystem: ecosystem, test: test, prepare: ecosystem.update)
      say("Asking #{agent.name}. It sees the failure and the files it needs, and can touch nothing.") if revival.verdict == :broken
      (revival.verdict == :remedied) ? mending.confirm : mending.run(revival.attempts.last)

      patch = ProjectPatch.new(source, draft)
      show(Reports::Mending.new(mending, patch, saved_to: mending.reason ? nil : save(repository, patch)))
    end

    # @return [String] a file in the current directory that was not there
    def save(repository, patch)
      base = "reanimate-#{repository.full_name.tr("/", "-")}"
      name = (0..).lazy.map { |n| "#{base}#{"-#{n}" if n.positive?}.patch" }.find { |file| !File.exist?(file) && !File.symlink?(file) }
      File.write(name, patch.text, mode: File::WRONLY | File::CREAT | File::EXCL)
      File.expand_path(name)
    end

    # The command the project itself uses, where Reanimator can find it.
    def suite_command(source, ecosystem)
      return ecosystem.test unless ecosystem.key == :ruby

      Discovery.new(Repository.at(source)).run.discovered_commands[:tests] || ecosystem.test
    end
  end
end
