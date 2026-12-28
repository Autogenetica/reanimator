# frozen_string_literal: true

module Reanimator
  module Reports
    # Renders cross-repository gate results. The point of section 10 is that a
    # family failure names the *edge* that broke, so every line leads with the
    # relationship rather than with whichever repository happened to run.
    class FamilyGates
      prepend Lines

      def initialize(family, results)
        @family = family
        @results = results
      end

      def render
        ([header] + modes + lines + [footer]).compact.join(BREAK)
      end

      private

      def header = "Family gates — #{@family.id}"

      # Of the checks that ran, or were refused; the others say they did not.
      def modes
        ran = @results.select(&:mode).map { |result| [result.gate.requires_repository, result.mode] }
        ran.empty? ? [] : Reports.modes(ran)
      end

      def lines
        return ["  (no gates declared or inferred)"] if @results.empty?

        @results.map do |result|
          detail = result.detail ? " — #{result.detail}" : ""
          timing = result.duration ? " (#{result.duration}s)" : ""
          "  #{Reports.glyph(result.status)} #{result.edge}#{detail}#{timing}"
        end
      end

      def footer
        broken = @results.select(&:failed?)
        return "BROKEN EDGE#{"S" unless broken.size == 1}: #{broken.map(&:edge).join("; ")}" if broken.any?
        return if @results.none?(&:verified?)

        unproven = @results.reject(&:verified?)
        unproven.empty? ? "All family edges hold." : "NOT PROVEN: #{unproven.map(&:edge).join("; ")}"
      end
    end
  end
end
