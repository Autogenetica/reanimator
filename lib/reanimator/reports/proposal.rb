# frozen_string_literal: true

module Reanimator
  module Reports
    # What the pull request says: what was wrong, how it was proven, and what
    # was not. In Markdown, which GitHub renders, so what comes from an agent
    # or the project is shown as plain text.
    class Proposal
      prepend Lines

      LONGEST = 400
      FILES = 100

      def initialize(patch, notes:, ecosystem:, proof:, test:, discovery:, beside: [], unchanged: nil)
        @patch = patch
        @notes = notes
        @ecosystem = ecosystem
        @proof = proof
        @test = test
        @discovery = discovery
        @beside = beside
        @unchanged = unchanged
      end

      def title = "Make it work on current #{@ecosystem.name} again"

      def render
        [
          "This project's tests no longer passed with current tools. This change brings them back.", "",
          "**What changed**", "", *files, "",
          *(@notes.any? ? ["**#{Reports.account(@notes)}**", "", *@notes.map { |note| "- #{plain(note)}" }, ""] : []),
          "**How it was proven**", "",
          "- Its own test suite, #{plain(@test)},#{ran} passed #{Reports.count(@proof.runs, "time")} in a row on `#{@ecosystem.image}`, in a container without network, from this change alone.",
          *sets, *untried, *(["- It holds #{@beside.join(" and ")} too, whose tests were not run."] if @beside.any?), *tests, "",
          "Opened with [Reanimator](https://github.com/Autogenetica/reanimator). Closing this pull request is a fine answer."
        ].join(BREAK)
      end

      private

      def files
        listed = @patch.files.map { |path, added, removed| "- #{plain(path)} (+#{added} -#{removed})" }
        (listed.size > FILES) ? [*listed.first(FILES), "- and #{listed.size - FILES} more"] : listed
      end

      # What this proves nothing about.
      def untried
        return ["- No other version of #{@ecosystem.name} was tried, not one that the project pins either, and which ones its CI names was not looked at."] unless @ecosystem.key == :ruby

        named = @discovery.all(:ci_ruby_matrix).flat_map { |fact| Array(fact.value) }.map(&:to_s).uniq
        others = named.reject { |version| version.start_with?(@ecosystem.image[/[\d.]+\z/].to_s) }
        return ["- No other version of Ruby was tried."] if others.empty?

        ["- Not tried: #{others.map { |version| plain(version) }.join(", ")}, which its CI names. Updated dependencies may have left older versions behind."]
      end

      def ran
        return " (how many tests it ran could not be read)" unless @proof.tests

        " of #{Reports.count(@proof.tests, "test")}#{", #{@proof.skipped} more skipped here," if @proof.skipped.positive?}"
      end

      def tests
        own, deciding = [test_code, looked(:runs)].map { |paths| paths.first(FILES).map { |path| plain(path) }.join(", ") }
        [
          ("- **Please look first at the files that hold tests**, which this also changes: #{own}. #{Reports.count(removed, "line")} of them #{(removed == 1) ? "was" : "were"} removed or replaced. Reanimator refuses edits that remove or change the common kinds of assertion, and does not know every kind." unless own.empty?),
          ("- These are likely to decide which tests run, so look at them too: #{deciding}." unless deciding.empty?),
          "- #{EVERY_FILE}"
        ].compact
      end

      def removed = @patch.files.sum { |path, _, gone| test_code.include?(path) ? gone : 0 }

      def test_code = @test_code ||= looked(:tests)

      def looked(what) = @patch.changes.select { |change| ChangeRules.look(change.path, change.was, change.now) == what }.map(&:path)

      # A suite can be several sets of tests, and a number does not say which.
      def sets
        before, after = [@unchanged, @proof].map { |attempt| attempt ? attempt.counts.values.flatten : [] }
        said = before.empty? ? "Without the change, no number of tests was seen" : "Without the change, the failing run showed #{tests_in(before)}"
        ["- #{said}; with it, #{after.empty? ? "none could be read either" : "it runs #{tests_in(after)}"}. A number does not say which tests: make sure that those that failed are still among them."]
      end

      def tests_in(sets) = sets.one? ? Reports.count(sets.first, "test") : "sets of #{sets.join(", ")} tests"

      # A code span, since GitHub finds mentions, issues and addresses in text
      # even where their marks are escaped, and in code it finds none.
      def plain(text)
        line = Printable.visible(Printable.line(text)).strip
        line = "#{line[0, LONGEST]}..." if line.length > LONGEST
        fence = "`" * (line.scan(/`+/).map(&:length).max.to_i + 1)
        line = " #{line} " if line.start_with?("`") || line.end_with?("`")
        line.empty? ? "(nothing)" : "#{fence}#{line}#{fence}"
      end
    end
  end
end
