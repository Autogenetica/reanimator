# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Reanimator
  # The front door (ADR-015): `reanimate owner/repo`, and answers to what it
  # asks. Everything between the look and the pull request is its business.
  class Reanimate
    USAGE = <<~TEXT
      Usage: reanimate owner/repo   (experimental)

      Looks at a project, asks what you want for it, does it, and asks again
      before anything is proposed. Nothing is changed on GitHub without that.
      It does not know every way to lay out a project, and can take a healthy
      one for broken: read what it says and shows before you agree.

        --agent claude|codex   whose judgement to use; the first one found
        --look                 only look: ask nothing, run nothing
        --yes                  take the suggested answer to every question.
                               Where you can write, that opens a pull request.
                               It never sends a private project to an agent.

      A change that was proven and not proposed is kept in
      ~/.local/state/reanimate (or $XDG_STATE_HOME/reanimate) until it is, or
      a newer one takes its place, or it no longer fits the project.

      Exits 0 when there is nothing left to do here, 1 when it could not do its
      work, and 2 when the project still needs something.
    TEXT
    NEEDS_MORE = 2

    def self.start(arguments)
      return ActionsSurface.print_report(USAGE) if arguments.intersect?(%w[--help -h])

      name, options = read(arguments)
      reanimate = nil
      reanimate = new(GitHubRepository.find(name), talk: Conversation.new(yes: options[:yes]), agent: options[:agent])
      exit NEEDS_MORE if reanimate.run(only_look: options[:look]) == :needs_more
    rescue Interrupt
      ActionsSurface.print_report("\nStopped. #{reanimate&.where_it_stands || "Nothing was proposed."}", out: $stderr)
      exit 130
    rescue Error => e
      ActionsSurface.print_report([Printable.line("reanimate: #{e.message}"), *(reanimate.where_it_stands if reanimate&.proposing?)].join("\n"), out: $stderr)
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

    # @return [Symbol] :done or :needs_more
    def run(only_look: false)
      show(Reports::FirstLook.new(@look))
      return :done if only_look
      return more("There is no one to ask here, so this is where it stops; --yes takes the suggested answers.") unless @talk.anyone?
      return more("It is archived, so nothing can be proposed there. Unarchive it first, in its settings on GitHub.") if @repository.archived?
      return more(last_one) if @repository.branch?(PullRequest::BRANCH)

      @changes.ready!
      kept = offer_kept if @changes.any?
      return kept if kept

      path = choose_path or return :done
      return more("\"#{path.title}\" is not built yet. So far there is: #{CarePath::ALL.select(&:built?).map(&:title).join(", ")}.") unless path.built?

      revive
    end

    # Whether GitHub has been asked to change something.
    def proposing? = @proposing == true

    # What a person has to know when this ends before its end.
    def where_it_stands
      kept = "The change is kept, and the next run offers it." if @changes.any?
      left = "It was being proposed: a branch named #{PullRequest::BRANCH} may be there, with or without a pull request."
      return [left, ("The change is kept. Without a pull request, delete that branch, and the next run offers it." if kept)].compact.join(" ") if proposing?

      ["Nothing was proposed.", kept].compact.join(" ")
    end

    # The last look at a change, whoever made it: an agent, or a hand on the
    # file it was kept in.
    # @raise [RepositoryError]
    def self.refuse_forbidden(patch)
      patch.changes.each do |change|
        raise RepositoryError, "it changes #{change.path}, which Reanimator does not propose." if change.path.match?(ChangeRules::OFF_LIMITS)
        raise RepositoryError, "it changes #{change.path}, which only its own tool may write." if change.path.match?(ChangeRules::LOCKFILES) && Ecosystem::ALL.none? { |ecosystem| ecosystem.lockfiles.include?(change.path) }
        next unless ChangeRules.guarded?(change.path, change.was)

        raise RepositoryError, "it changes what #{change.path} checks, or skips a test." if ChangeRules.weaker?(*[change.was, change.now].map { |bytes| bytes.to_s.dup.force_encoding("UTF-8").scrub }, path: change.path)
      end
    end

    private

    def more(text)
      say(text)
      :needs_more
    end

    # What became of the last change, where its branch is still there.
    def last_one
      state, address = @repository.proposal
      return "Its last change is still open: #{address}. Merge or close it, and run this again." if state == :open

      "The branch #{PullRequest::BRANCH} is still there#{", though its pull request was #{state}: #{address}" if state}#{", without a pull request" unless state}. Delete the branch, and run this again."
    end

    def show(report) = say("\n#{report.render}\n")

    def say(text) = ActionsSurface.print_report(text) && nil

    def choose_path = @talk.choose(CarePath::ALL.map(&:title), suggested: CarePath::ALL.index(@look.suggested))&.then { |index| CarePath::ALL[index] }

    def ecosystem = @ecosystem ||= @look.ecosystem || raise(RepositoryError, "no language Reanimator knows yet was found in its root folder.")

    # @yieldparam source [String] the project as it is
    # @yieldparam draft [String] a copy to work on
    def with_copies
      ecosystem
      raise RepositoryError, "it is installed with #{@look.other_tool}, which Reanimator cannot use yet." if @look.other_tool
      raise RepositoryError, "it has submodules, which are not fetched yet, so its tests could fail for want of them." if @look.submodules?
      raise RepositoryError, "#{@look.without_tests}. Writing some comes first, and is not built yet." if @look.suite? == false

      Dir.mktmpdir("reanimate-") do |place|
        source = @repository.fetch(File.join(File.realpath(place), "source"))
        draft = File.join(File.dirname(source), "draft")
        tree = ProjectFiles.new(source)
        unread = ecosystem.lockfiles.find { |file| tree.file?(file) && tree.text(file).nil? }
        raise RepositoryError, "#{unread} is too large, or no text, so what is installed could not be compared with it." if unread

        odd = ecosystem.lockfiles.find { |file| tree.program?(file) }
        raise RepositoryError, "#{odd} is marked as a program, so a change to it could not be proposed. Take that mark away first (chmod -x)." if odd

        FileUtils.cp_r(source, draft)
        yield source, draft
      end
    end

    # The other languages it holds, by name.
    def beside = @look.ecosystems.map(&:name) - [ecosystem.name]

    def revive
      agent = @agent && TextAgent.named(@agent)
      with_copies do |source, draft|
        test = suite_command(source)
        say("Finding out whether it works. Installing it can take minutes.#{" Only its #{ecosystem.name} tests are run, not those of #{beside.join(" and ")}." if beside.any?}")
        revival = Revival.new(Workbench.new(source, ecosystem: ecosystem, test: test), ecosystem).run
        show(Reports::Revival.new(ecosystem, revival))
        next released if revival.verdict == :works

        mending = mend(draft, test, revival, agent)
        patch = ProjectPatch.new(source, draft)
        next more("It passed with nothing changed, so the first try failed for another reason, such as the network. Run this again to be sure.") if patch.empty? && !mending.reason

        show(Reports::Mending.new(mending, patch))
        next :needs_more if mending.reason

        propose(source, patch, mending.notes, mending.proof, test)
      end
    end

    def released
      return say("There is nothing to bring back.") || :done if @look.unreleased.zero?

      more("What it needs is a release: #{Reports.count(@look.unreleased, "change")} never reached its users. Making one is not built yet.")
    end

    def mend(draft, test, revival, agent)
      revival.lockfiles.each { |file, content| ProjectFiles.new(draft).write(file, content) }
      agent ||= TextAgent.any if revival.verdict == :broken
      mending = Mending.new(agent, draft: draft, ecosystem: ecosystem, test: test, prepare: ecosystem.update, seen: revival.attempts.map(&:counts).reduce { |one, other| SuiteOutput.most(one, other) })
      if revival.verdict == :remedied
        mending.confirm
      else
        ask_to_share(agent)
        mending.run(revival.attempts.last)
      end
      mending
    end

    # What a public project says is public. A private one's goes to the agent's
    # maker only when its owner says so.
    def ask_to_share(agent)
      sent = "the failure, the files that the failure names, the names of all its files, its manifests and test helpers, and any file it then asks for"
      say("Asking #{agent.name}, with your login. It is sent, as text: #{sent}. It has no tools.")
      return unless @repository.private?

      raise RepositoryError, "nothing was sent to #{agent.name}." unless @talk.agree?("#{@repository.full_name} is private. Send #{agent.name} that?", in_person: true)
    end

    # The change is kept before anyone is asked, so no answer loses it, and
    # the question comes after all of what would be sent.
    # @param proof [Workbench::Attempt]
    def propose(source, patch, notes, proof, test)
      self.class.refuse_forbidden(patch)
      @changes.keep(patch, notes)
      unchanged = without_it(source, test)
      return works_without_it if unchanged.passed?
      return loses_tests(proof, unchanged) if SuiteOutput.lost(unchanged.counts, proof.counts)

      proposal = Reports::Proposal.new(patch, notes: notes, ecosystem: ecosystem, proof: proof, test: test, discovery: Discovery.new(Repository.at(source)).run, beside: beside, unchanged: unchanged)
      say("\nThe change:\n\n#{patch.text(except: ecosystem.lockfiles)}\nThe pull request would say:\n\n#{proposal.title}\n\n#{proposal.render}\n")
      unless @repository.writable?
        say("You cannot write to #{@repository.full_name}, so nothing can be proposed there. To use the change in a fork: git apply #{@changes.as_patch(patch)}")
        return :done
      end

      agreed = @talk.agree?("Open this as a pull request on #{@repository.full_name}?", more: {%w[d see\ every\ line] => -> { say(patch.text) }})
      return not_now unless agreed

      @proposing = true
      address = PullRequest.new(@repository, patch: patch).open(title: proposal.title, body: proposal.render)
      @proposing = false
      @changes.forget
      say("Opened: #{address}") || :done
    end

    # The first failure can have been the network's, or an unlucky order's, and
    # weeks can lie between a change and its proposal.
    # @return [Workbench::Attempt]
    def without_it(source, test)
      say("Making sure that it still fails without the change.")
      Workbench.new(source, ecosystem: ecosystem, test: test).attempt("as it is")
    end

    def loses_tests(proof, unchanged)
      @changes.forget
      had, has = SuiteOutput.lost(unchanged.counts, proof.counts)
      more("Where #{Reports.count(had, "test")} ran without the change, #{proof.tests ? "only #{has} did with it" : "it does not say how many did with it"}. The others may not pass, so nothing was proposed, and the change was dropped.")
    end

    def works_without_it
      @changes.forget
      more("It passes without the change too, so what failed before was something else, such as the network, or a test that fails now and then. Nothing was proposed, and the change was dropped.")
    end

    def not_now
      return more("Nothing was proposed. The change is not kept any more: another run took it.") unless @changes.any?

      say("Kept. Run reanimate #{@repository.full_name} again to open it.") || :done
    end

    # A change proven in an earlier run, proven again against the project as
    # it is now.
    # @return [Symbol, nil] how this run ended with it, or nil to go on
    def offer_kept
      return unless @talk.agree?("A change proven on #{@changes.kept_at.strftime("%-d %B %Y")} was not proposed yet. Use it? If not, a new one takes its place.")

      with_copies do |source, draft|
        proof = prove_kept(source, draft)
        propose(source, ProjectPatch.new(source, draft), @changes.notes, proof, suite_command(source)) if proof
      end
    end

    # @return [Workbench::Attempt, nil]
    def prove_kept(source, draft)
      @changes.apply(draft)
      self.class.refuse_forbidden(ProjectPatch.new(source, draft))
      say("Proving it once more.")
      proof = Workbench.new(draft, ecosystem: ecosystem, test: suite_command(source)).attempt("the kept change", repeat: true, changed: ProjectPatch.new(source, draft).paths - ecosystem.lockfiles)
      return proof if proof.passed?

      raise RepositoryError, Reports::Revival::STAGES[:moved] if proof.stage == :moved

      # It may be the network, or an unlucky order, so that alone costs nothing.
      say("It did not pass this time: #{Reports::Revival::STAGES[proof.stage]}. It is kept, and the next run offers it again.")
    rescue RepositoryError => e
      @changes.forget
      say("That change does not hold any more, so it was dropped: #{e.message}")
      nil
    end

    # The command the project itself uses, where Reanimator can find it.
    def suite_command(source)
      return ecosystem.test unless ecosystem.key == :ruby

      Discovery.new(Repository.at(source)).run.discovered_commands[:tests] || ecosystem.test
    end
  end
end
