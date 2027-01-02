# frozen_string_literal: true

module Reanimator
  module Reports
    # What the pull request says: what was wrong, how it was proven, and what
    # was not. In Markdown, which GitHub renders, so what comes from an agent
    # or the project is shown as plain text.
    class Proposal
      prepend Lines

      def initialize(patch, notes:, ecosystem:, proof:, test:, discovery:)
        @patch = patch
        @notes = notes
        @ecosystem = ecosystem
        @proof = proof
        @test = test
        @discovery = discovery
      end

      def title = "Make it work on current #{@ecosystem.name} again"

      def render
        [
          "This project's tests no longer passed with current tools. This change brings them back.", "",
          "**What changed**", "", *@patch.files.map { |path, added, removed| "- #{plain(path)} (+#{added} -#{removed})" }, "",
          *(@notes.any? ? ["**#{Reports.account(@notes)}**", "", *@notes.map { |note| "- #{plain(note)}" }, ""] : []),
          "**How it was proven**", "",
          "- Its own test suite, `#{@test.tr("`", "'")}`,#{ran} passed #{Reports.count(@proof.runs, "time")} in a row on `#{@ecosystem.image}`, in a container without network, from this change alone.",
          *untried, *tests, "",
          "Opened with [Reanimator](https://github.com/Autogenetica/reanimator). Closing this pull request is a fine answer."
        ].join(BREAK)
      end

      private

      # What this proves nothing about.
      def untried
        return ["- No other version of #{@ecosystem.name} was tried, and which ones its CI names was not looked at."] unless @ecosystem.key == :ruby

        named = @discovery.all(:ci_ruby_matrix).flat_map { |fact| Array(fact.value) }.map(&:to_s).uniq
        others = named.reject { |version| version.start_with?(@ecosystem.image[/[\d.]+\z/].to_s) }
        return ["- No other version of Ruby was tried."] if others.empty?

        ["- Not tried: #{others.map { |version| plain(version) }.join(", ")}, which its CI names. Updated dependencies may have left older versions behind."]
      end

      def ran
        return " (it does not say how many tests it ran)" unless @proof.tests

        " of #{Reports.count(@proof.tests, "test")}#{", #{@proof.skipped} more skipped here," if @proof.skipped.positive?}"
      end

      def tests
        own, deciding = [Reanimator::Mending::TESTS, Reanimator::Mending::RUNS_TESTS].map { |pattern| @patch.paths.grep(pattern).map { |path| plain(path) }.join(", ") }
        [
          ("- **Please look first at the tests' own code**, which this also changes: #{own}. #{Reports.count(removed, "line")} of it #{(removed == 1) ? "was" : "were"} removed or replaced. Reanimator refuses edits that remove the common kinds of assertion, and does not know every kind." unless own.empty?),
          ("- This changes files that can decide which tests run: #{deciding}." unless deciding.empty?)
        ].compact
      end

      def removed = @patch.files.sum { |path, _, gone| path.match?(Reanimator::Mending::TESTS) ? gone : 0 }

      # Nothing in it is a link, a mention, an image or HTML.
      def plain(text) = Printable.line(text).gsub(/[\\`*_\[\]<>#@!|&]/) { |mark| "&##{mark.ord};" }
    end
  end
end
