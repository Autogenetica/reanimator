# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Reanimator
  # The front door (ADR-015): `reanimate owner/repo`, and answers to what it
  # asks. Everything between the look and the pull request is its business.
  class Reanimate
    USAGE = <<~TEXT
      Usage: reanimate owner/repo

      Looks at a project, asks what you want for it, does it, and asks again
      before anything leaves this machine.

        --agent claude|codex   whose judgement to use; the first one found
        --look                 only look: ask nothing, run nothing
        --yes                  take the suggested answer to every question,
                               which opens a pull request where you can write
    TEXT
    # The paths that can be carried out so far.
    BUILT = %i[revive].freeze

    def self.start(arguments)
      return ActionsSurface.print_report(USAGE) if arguments.intersect?(%w[--help -h])

      name, options = read(arguments)
      new(GitHubRepository.find(name), talk: Conversation.new(yes: options[:yes]), agent: options[:agent]).run(only_look: options[:look])
    rescue Interrupt
      ActionsSurface.print_report("\nStopped. Nothing left this machine.", out: $stderr)
      exit 130
    rescue Error => e
      ActionsSurface.print_report(Printable.line("reanimate: #{e.message}"), out: $stderr)
      exit 1
    end

    # @return [Array(String, Hash)]
    def self.read(arguments)
      rest = arguments.dup
      options = {look: !rest.delete("--look").nil?, yes: !rest.delete("--yes").nil?}
      _, options[:agent] = rest.slice!(rest.index("--agent"), 2) if rest.include?("--agent")
      raise RepositoryError, USAGE.lines.first.strip if rest.size != 1 || (options.key?(:agent) && options[:agent].nil?)

      [rest.first, options]
    end

    def initialize(repository, talk:, agent: nil, look: FirstLook.at(repository), changes: ProvenChanges.new(repository))
      @repository = repository
      @talk = talk
      @agent = agent
      @look = look
      @changes = changes
    end

    def run(only_look: false)
      show(Reports::FirstLook.new(@look))
      return if only_look
      return say("There is no one to ask here, so this is where it stops; --yes takes the suggested answers.") unless @talk.anyone?
      return say("Its last change is still open there, on the branch #{PullRequest::BRANCH}: https://github.com/#{@repository.full_name}/pulls. Merge or close it, delete the branch, and run this again.") if @repository.branch?(PullRequest::BRANCH)
      return if @changes.any? && @repository.writable? && offer_kept

      path = choose_path or return
      return say("\"#{path.title}\" is not built yet. So far there is: #{BUILT.map { |key| CarePath.fetch(key).title }.join(", ")}.") unless BUILT.include?(path.key)

      revive
    end

    # It may have been edited since it was kept.
    def self.refuse_weaker(source, draft)
      weaker = ProjectPatch.new(source, draft).files.map(&:first).grep(Mending::TESTS).find do |path|
        before, after = [source, draft].map { |root| File.join(root, path).then { |full| File.file?(full) ? File.read(full, encoding: "UTF-8").scrub : "" } }
        Mending.weaker?(before, after)
      end
      raise RepositoryError, "It changes #{weaker} to check less than before, or to skip a test." if weaker
    end

    private

    def show(report) = say("\n#{report.render}\n")

    def say(text) = ActionsSurface.print_report(text)

    def choose_path = @talk.choose(CarePath::ALL.map(&:title), suggested: CarePath::ALL.index(@look.suggested))&.then { |index| CarePath::ALL[index] }

    def ecosystem = @ecosystem ||= @look.ecosystems.first || raise(RepositoryError, "no language Reanimator knows yet was found in its root folder.")

    # @yieldparam source [String] the project as it is
    # @yieldparam draft [String] a copy to work on
    def with_copies
      raise RepositoryError, "it has no tests to run. Writing some comes first, and is not built yet." if @look.suite? == false

      Dir.mktmpdir("reanimate-") do |place|
        source = @repository.fetch(File.join(File.realpath(place), "source"))
        draft = File.join(File.dirname(source), "draft")
        FileUtils.cp_r(source, draft)
        yield source, draft
      end
    end

    def revive
      agent = @agent && TextAgent.named(@agent)
      with_copies do |source, draft|
        test = suite_command(source)
        say("Finding out whether it works. Installing it can take minutes.")
        revival = Revival.new(Workbench.new(source, ecosystem: ecosystem, test: test), ecosystem).run
        show(Reports::Revival.new(ecosystem, revival))
        next say(released) if revival.verdict == :works

        mending = mend(draft, test, revival, agent)
        patch = ProjectPatch.new(source, draft)
        show(Reports::Mending.new(mending, patch))
        propose(source, draft, patch, mending.notes, mending.steady_runs) unless mending.reason
      end
    end

    def released
      return "There is nothing to bring back." if @look.unreleased.zero?

      "What it needs is a release: #{Reports.count(@look.unreleased, "change")} never reached its users. Making one is not built yet."
    end

    def mend(draft, test, revival, agent)
      revival.lockfiles.each { |file, content| File.binwrite(File.join(draft, file), content) }
      agent ||= TextAgent.any if revival.verdict == :broken
      mending = Mending.new(agent, draft: draft, ecosystem: ecosystem, test: test, prepare: ecosystem.update)
      if revival.verdict == :remedied
        mending.confirm
      else
        say("Asking #{agent.name}. It sees the failure and the files it needs, and can touch nothing.")
        mending.run(revival.attempts.last)
      end
      mending
    end

    # The change is kept before anyone is asked, so no answer loses it.
    def propose(source, draft, patch, notes, runs)
      @changes.keep(patch, notes)
      return say("You cannot write to #{@repository.full_name}, so nothing can be proposed there. The change is kept in #{@changes.file}.") unless @repository.writable?

      agreed = @talk.agree?("Open this as a pull request on #{@repository.full_name}?", more: {"d" => -> { say(patch.text) }})
      return say("Kept. Run reanimate #{@repository.full_name} again to open it.") unless agreed

      proposal = Reports::Proposal.new(patch, notes: notes, ecosystem: ecosystem, runs: runs, discovery: Discovery.new(Repository.at(source)).run)
      address = PullRequest.new(@repository, source: source, draft: draft, patch: patch).open(title: proposal.title, body: proposal.render)
      @changes.forget
      say("Opened: #{address}")
    end

    # A change proven in an earlier run, proven again against the project as
    # it is now.
    # @return [Boolean] whether that settled this run
    def offer_kept
      return false unless @talk.agree?("A change proven on #{@changes.kept_at.strftime("%-d %B")} was not proposed yet. Use it?")

      with_copies do |source, draft|
        runs = prove_kept(source, draft) or next false

        propose(source, draft, ProjectPatch.new(source, draft), @changes.notes, runs)
        true
      end
    end

    # @return [Integer, nil] how often in a row the suite passed with it
    def prove_kept(source, draft)
      ProjectPatch.apply(@changes.file, draft)
      self.class.refuse_weaker(source, draft)
      say("Proving it once more.")
      result = Workbench.new(draft, ecosystem: ecosystem, test: suite_command(source)).attempt("the kept change", repeat: true)
      raise RepositoryError, Reports::Revival::STAGES[result.stage] unless result.passed?

      result.runs
    rescue RepositoryError => e
      say("That change does not hold any more: #{e.message}")
      nil
    end

    # The command the project itself uses, where Reanimator can find it.
    def suite_command(source)
      return ecosystem.test unless ecosystem.key == :ruby

      Discovery.new(Repository.at(source)).run.discovered_commands[:tests] || ecosystem.test
    end
  end
end
