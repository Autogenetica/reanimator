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

        ["Brought back. The suite passed #{Reports.count(@mending.steady_runs, "time")} in a row, in a container the agent had no part in.", "", "What changed:",
          *@mending.notes.map { |note| "  - #{note}" }, "", "Files:", *@patch.files.map { |path, added, removed| "  - #{path} (+#{added} -#{removed})#{look(path)}" }].join(BREAK)
      end

      private

      def look(path) = (path.match?(Reanimator::Mending::TESTS) ? "  <- the tests' own code: look at this one" : "")
    end
  end
end
