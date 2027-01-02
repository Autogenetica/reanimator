# frozen_string_literal: true

module Reanimator
  module Reports
    # Whether a project works today, and what brought it back, if anything did.
    class Revival
      prepend Lines

      STAGES = {prepare: "its dependencies could not be updated", install: "it did not install", test: "it installed, and its tests FAILED",
                unsteady: "its tests pass, but not every time",
                moved: "installing it writes its lockfile, or a file of the change, anew, so what was tested is not what anyone would get",
                fewer: "its tests pass, but fewer of them ran than before",
                empty: "its test command succeeded and ran NO test, which shows nothing",
                passed: "it installed, and its tests passed"}.freeze

      def initialize(ecosystem, revival)
        @ecosystem = ecosystem
        @revival = revival
      end

      def render = ["Does it work on current #{@ecosystem.name} (#{@ecosystem.image})?", *attempts, "", *conclusion].join(BREAK)

      private

      def attempts = @revival.attempts.map { |attempt| "  #{Reports.glyph(attempt.passed? ? :verified : :failed)} #{attempt.name}: #{STAGES.fetch(attempt.stage)}#{left_out(attempt)}" }

      def left_out(attempt)
        return ", but how many ran could not be read: make sure that some did" if attempt.passed? && attempt.tests.nil?

        skipped(attempt)
      end

      def skipped(attempt) = (attempt.passed? && attempt.skipped.positive?) ? ", but #{attempt.skipped} more were SKIPPED here" : ""

      def conclusion
        case @revival.verdict
        when :works then ["It works as it is."]
        when :remedied then [@revival.changed.any? ? "Updating its dependencies is enough: only #{@revival.changed.join(", ")} would change. No code has to." : "It passed the second time, and no file of the project had to change for that."]
        else ["It needs a repair. Where it stopped: #{@revival.reason}"]
        end
      end
    end
  end
end
