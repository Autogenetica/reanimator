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
          "What changed:", *@patch.files.map { |path, added, removed| "  - #{path} (+#{added} -#{removed})#{look(path)}" }, "  #{EVERY_FILE}", "",
          "#{Reports.account(@mending.notes)}:", *@mending.notes.map { |note| "  - #{note}" }].join(BREAK)
      end

      private

      def counted
        proof = @mending.proof
        return " How many tests ran could not be read: make sure that some did." unless proof.tests

        " At least #{Reports.count(proof.tests, "test")} ran each time#{", and #{proof.skipped} more were SKIPPED" if proof.skipped.positive?}."
      end

      def look(path)
        change = @patch.changes.find { |candidate| candidate.path == path }
        {tests: "  <- holds tests: look at this one", runs: "  <- can decide which tests run: look at this one"}[ChangeRules.look(path, change.was, change.now)]
      end
    end
  end
end
