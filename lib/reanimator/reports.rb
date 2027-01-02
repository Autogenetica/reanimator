# frozen_string_literal: true

module Reanimator
  # Plain-text reporters. They build deterministic strings with no color or
  # TTY dependency so they are trivially testable; the CLI layers on boxes and
  # color when a human is watching. The output style mirrors the specification's
  # own artifacts (the section 15 GitHub check and the Appendix A baseline).
  module Reports
    # Status glyphs shared across reporters.
    GLYPH = {
      verified: "✓",
      failed: "✗",
      missing_evidence: "•",
      skipped: "◦",
      unavailable: "○",
      accepted_risk: "!",
      planned: "…",
      error: "✗"
    }.freeze

    module_function

    def glyph(status) = GLYPH.fetch(status.to_sym, "·")

    # Human-readable label for a result status.
    def status_label(status)
      status.to_s.tr("_", " ")
    end

    # How the checks of several repositories ran: one line where all ran
    # alike, and otherwise who ran how. One that ran unconfined is never
    # hidden behind the others.
    # @param ran [Array<Array(String, String)>] each repository, and its mode
    # @return [Array<String>]
    def modes(ran)
      by_mode = ran.group_by(&:last).transform_values { |pairs| pairs.map(&:first).uniq }
      return ["Mode: #{by_mode.keys.first || "read-only (planned)"}"] if by_mode.size < 2

      ["Mode:"] + by_mode.map { |mode, names| "  #{mode} — #{names.join(", ")}" }
    end

    # "1 repository" / "3 repositories". Every reporter needs to put a number
    # in front of a noun, and each had grown its own spelling of it - which is
    # how a user eventually reads "1 repositorys".
    def count(size, singular, plural = "#{singular}s")
      "#{size} #{(size == 1) ? singular : plural}"
    end

    # Said with every change, as no list of such files is complete.
    EVERY_FILE = "Any file of a change can decide which tests run, and what they check: look at each. The marks only say where to begin."

    # The heading over an agent's own account. With more than one step, what
    # an early one says may be undone by the end.
    def account(notes) = (notes.size > 1) ? "Its steps, in the words of what made it; a later one can undo an earlier one" : "Why, in the words of what made it"
  end
end
