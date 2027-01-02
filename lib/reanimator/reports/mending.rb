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

        ["Brought back. The suite passed #{Reports.count(@mending.proof.runs, "time")} in a row, in a container the agent had no part in.#{counted}", "",
          "What changed:", *@patch.files.map { |path, added, removed| "  - #{path} (+#{added} -#{removed})#{look(path)}" }, "",
          "#{Reports.account(@mending.notes)}:", *@mending.notes.map { |note| "  - #{note}" }].join(BREAK)
      end

      private

      def counted
        proof = @mending.proof
        return " How many tests ran could not be read: make sure that some did." unless proof.tests

        " At least #{Reports.count(proof.tests, "test")} ran each time#{", and #{proof.skipped} more were SKIPPED" if proof.skipped.positive?}."
      end

      def look(path)
        return "  <- holds tests: look at this one" if @patch.changes.any? { |change| change.path == path && Reanimator::ChangeRules.test_code?(path, change.was) }

        path.match?(Reanimator::ChangeRules::RUNS_TESTS) ? "  <- can decide what runs: look at this one" : ""
      end
    end
  end
end
