# frozen_string_literal: true

module Reanimator
  module Reports
    # What the pull request says: what was wrong, how it was proven, and what
    # was not. In Markdown, which GitHub renders, so what comes from an agent
    # or the project is shown as plain text.
    class Proposal
      prepend Lines

      def initialize(patch, notes:, ecosystem:, runs:, discovery:)
        @patch = patch
        @notes = notes
        @ecosystem = ecosystem
        @runs = runs
        @discovery = discovery
      end

      def title = "Make it work on current #{@ecosystem.name} again"

      def render
        [
          "This project's tests no longer passed with current tools. This change brings them back.", "",
          "**What changed**", "", *@notes.map { |note| "- #{plain(note)}" }, "",
          "**How it was proven**", "",
          "- Its own test suite passed #{Reports.count(@runs, "time")} in a row on `#{@ecosystem.image}`, in a container without network, from this change alone.",
          *untried, *tests, "",
          "Opened with [Reanimator](https://github.com/Autogenetica/reanimator). Closing this pull request is a fine answer."
        ].join(BREAK)
      end

      private

      # The versions its CI names, none of which this proves anything about.
      def untried
        named = @discovery.all(:ci_ruby_matrix).flat_map { |fact| Array(fact.value) }.map(&:to_s).uniq
        others = named.reject { |version| version.start_with?(@ecosystem.image[/[\d.]+\z/].to_s) }
        others.empty? ? [] : ["- Not tried: #{others.map { |version| plain(version) }.join(", ")}, which its CI names. Updated dependencies may have left older versions behind."]
      end

      def tests
        touched = @patch.files.map(&:first).grep(Reanimator::Mending::TESTS)
        touched.empty? ? [] : ["- **Please look first at the tests' own code**, which this also changes: #{touched.map { |path| plain(path) }.join(", ")}. They hold no fewer checks and no new skips."]
      end

      # Nothing in it is a link, a mention, an image or HTML.
      def plain(text) = Printable.line(text).gsub(/[\\`*_\[\]<>#@!|&]/) { |mark| "&##{mark.ord};" }
    end
  end
end
