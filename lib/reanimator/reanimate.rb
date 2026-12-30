# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Reanimator
  # The front door: `reanimate owner/repo` (ADR-015).
  module Reanimate
    USAGE = <<~TEXT
      Usage: reanimate owner/repo [--check | --mend [--agent claude|codex] | --open PATCH]

        --check   also install it and run its tests, in containers that hold a
                  copy of it and nothing else of this machine (needs Docker)
        --mend    also bring it back if it does not work, with your own agent's
                  judgement where updating its dependencies is not enough, and
                  save the change as a patch; nothing is sent anywhere
        --open    prove a saved patch once more, then open it as a pull request
                  with your own gh; only where you can write
    TEXT

    module_function

    def start(arguments)
      return ActionsSurface.print_report(USAGE) if arguments.intersect?(%w[--help -h])

      name, options = read(arguments)
      look = FirstLook.at(GitHubRepository.find(name))
      show(Reports::FirstLook.new(look))
      return open_saved(look, options[:open]) if options[:open]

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
      if (at = rest.index("--open"))
        _, options[:open] = rest.slice!(at, 2)
        raise RepositoryError, "#{options[:open].inspect} is not a saved patch." unless options[:open] && File.file?(options[:open])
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
      show(Reports::Mending.new(mending, patch, saved_to: mending.reason ? nil : save(repository, patch, mending.notes)))
    end

    # @return [String] a file in the current directory that was not there
    def save(repository, patch, notes)
      base = "reanimate-#{repository.full_name.tr("/", "-")}"
      name = (0..).lazy.map { |n| "#{base}#{"-#{n}" if n.positive?}.patch" }.find { |file| !File.exist?(file) && !File.symlink?(file) }
      File.write(name, "#{notes.map { |note| "- #{note}\n" }.join}\n#{patch.text}", mode: File::WRONLY | File::CREAT | File::EXCL)
      File.expand_path(name)
    end

    # A saved patch may have been edited since it was made.
    def refuse_weaker(source, draft)
      weaker = ProjectPatch.new(source, draft).files.map(&:first).grep(Mending::TESTS).find do |path|
        before, after = [source, draft].map { |root| File.join(root, path).then { |full| File.file?(full) ? File.read(full, encoding: "UTF-8").scrub : "" } }
        Mending.weaker?(before, after)
      end
      raise RepositoryError, "It changes #{weaker} to check less than before, or to skip a test. Nothing was proposed." if weaker
    end

    # What a saved patch says of itself, above the change.
    def notes_in(file) = File.read(file, encoding: "UTF-8").scrub[/\A.*?(?=^diff --git )/m].to_s.lines.grep(/\A- /).map { |line| Printable.line(line.delete_prefix("- ").strip) }

    def open_saved(look, file)
      repository = look.repository
      raise RepositoryError, "You cannot write to #{repository.full_name}, so nothing can be proposed there." unless repository.writable?

      ecosystem = look.ecosystems.first or raise RepositoryError, "no language Reanimator knows yet was found in its root folder."
      Dir.mktmpdir("reanimate-") do |place|
        source = repository.fetch(File.join(File.realpath(place), "source"))
        draft = File.join(File.dirname(source), "draft")
        FileUtils.cp_r(source, draft)
        ProjectPatch.apply(file, draft)
        refuse_weaker(source, draft)
        say("Proving the saved change once more, in a container.")
        result = Workbench.new(draft, ecosystem: ecosystem, test: suite_command(source, ecosystem)).attempt("the saved patch", repeat: true)
        raise RepositoryError, "It does not hold: #{Reports::Revival::STAGES[result.stage]}. Nothing was proposed." unless result.passed?

        patch = ProjectPatch.new(source, draft)
        text = Reports::Proposal.new(patch, notes: notes_in(file), ecosystem: ecosystem, runs: result.runs, discovery: Discovery.new(Repository.at(source)).run)
        say("Opened: #{PullRequest.new(repository, source: source, draft: draft, patch: patch).open(title: text.title, body: text.render)}")
      end
    end

    # The command the project itself uses, where Reanimator can find it.
    def suite_command(source, ecosystem)
      return ecosystem.test unless ecosystem.key == :ruby

      Discovery.new(Repository.at(source)).run.discovered_commands[:tests] || ecosystem.test
    end
  end
end
