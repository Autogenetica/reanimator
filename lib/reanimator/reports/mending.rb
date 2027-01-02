# frozen_string_literal: true

module Reanimator
  module Reports
    # What an agent changed to bring a project back, and what of it a person
    # should look at first.
    class Mending
      prepend Lines

      # @param patch [Patch] what would be proposed
      def initialize(mending, patch)
        @mending = mending
        @patch = patch
      end

      def render
        return ["Not brought back. #{@mending.reason}", "Nothing was proposed."].join(BREAK) if @mending.reason

        ["Brought back. The suite passed #{Reports.count(@mending.proof.runs, "time")} in a row, in a container the agent had no part in.", "",
          "What changed:", *@patch.files.map { |path, added, removed| "  - #{path} (+#{added} -#{removed})#{look(path)}" }, "",
          "#{Reports.account(@mending.notes)}:", *@mending.notes.map { |note| "  - #{note}" }].join(BREAK)
      end

      private

      def look(path)
        return "  <- the tests' own code: look at this one" if @patch.changes.any? { |change| change.path == path && Reanimator::ChangeRules.test_code?(path, change.was) }

        path.match?(Reanimator::ChangeRules::RUNS_TESTS) ? "  <- can decide what runs: look at this one" : ""
      end
    end
  end
end
