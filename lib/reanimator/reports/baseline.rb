# frozen_string_literal: true

module Reanimator
  module Reports
    # A full single-repository baseline report. It separates verified, failed,
    # and unproven criteria the way section 14 requires, states the mode
    # plainly (read-only/planned vs executed), and ends with the promise that
    # nothing was changed.
    class Baseline
      def initialize(baseline)
        @baseline = baseline
      end

      def render
        [
          header,
          criteria_section,
          proof_gap_section,
          accepted_risk_section,
          notes_section,
          "NO SOURCE CHANGES WERE MADE"
        ].compact.join("\n\n")
      end

      private

      def accepted_risk_section
        risks = @baseline.accepted_risks
        return if risks.empty?

        lines = risks.map { |r| "  #{Reports.glyph(:accepted_risk)} #{r.criterion.id}: #{r.detail}" }
        (["Accepted risk (waived) — counted as risk, not verified vitality:"] + lines).join("\n")
      end

      def header
        contract = @baseline.contract
        intent = "#{contract.intent} (#{contract.intent_confirmed? ? "confirmed" : "provisional"})"
        # The baseline owns which criteria the rate is measured over, so the
        # fraction and the percentage cannot drift apart.
        rated = @baseline.rated_required
        accepted = @baseline.accepted_risks.size
        vvr = "Verified Vitality Rate: #{rate_of(rated)}"
        vvr += ", #{accepted} accepted risk" if accepted.positive?
        vvr += ")"
        [
          "Baseline — #{@baseline.repository.full_name}",
          "State:   #{@baseline.state.to_s.upcase.tr("_", " ")} — #{@baseline.state.meaning}",
          "Mode:    #{mode}",
          "Intent:  #{intent}",
          "Profile: #{contract.profile.id} (#{contract.profile_source})",
          "Contract: #{@baseline.policy_version}",
          vvr
        ].join("\n")
      end

      # A rate over no required checks is not 100%: there was nothing to
      # verify, and the baseline says so by having no rate (ADR-013).
      def rate_of(rated)
        return "n/a (no required checks" if @baseline.nothing_required?
        rate = @baseline.verified_vitality_rate
        return "n/a (no required check left to verify" unless rate

        rate = (rate * 100).round
        # What was verified may be inspections only; the rate then measures
        # upkeep, and must not read as proof beside an Unproven state.
        upkeep = @baseline.proof_gap ? "; none runs the code" : ""
        "#{rate}% (#{rated.count(&:verified?)}/#{rated.size} required#{upkeep}"
      end

      # States what actually happened: an executed run says whether egress was
      # denied, whether checks were confined and under which limits, and a
      # refused run says why nothing ran.
      def mode
        boundary = @baseline.boundary
        if @baseline.execution_refused?
          "not executed — #{boundary.refusal}"
        elsif @baseline.executed?
          "executed (bounded, read-only; #{boundary.summary})"
        else
          "read-only (planned)"
        end
      end

      def criteria_section
        lines = @baseline.results.map do |result|
          mark = result.required? ? "*" : " "
          timing = result.duration ? " (#{result.duration}s)" : ""
          detail = result.detail ? " — #{result.detail}" : ""
          "  #{Reports.glyph(result.status)}#{mark} #{result.criterion.id}: #{result.criterion.claim}#{detail}#{timing}"
        end
        (["Criteria (* = required):"] + lines).join("\n")
      end

      # Unproven alone would leave the reader guessing what is missing, so
      # say why nothing was proven and, where the owner can fix it by
      # declaring a check, how.
      def proof_gap_section
        gap = @baseline.proof_gap
        return unless gap
        return gap unless @baseline.no_code_check?

        profile = @baseline.contract.profile.id
        <<~TEXT.chomp
          #{gap}
          The #{profile} profile requires no check that runs the code here. Reanimator
          infers them for Ruby gems, Ruby CLIs and Rails apps; for anything else, declare
          a command in .reanimator.yml, or set required: true on one you already declare:
            acceptance:
              checks:
                - id: tests
                  run: "<your test command>"
                  required: true
        TEXT
      end

      def notes_section
        return if @baseline.contract.notes.empty?

        (["Notes:"] + @baseline.contract.notes.map { |n| "  - #{n}" }).join("\n")
      end
    end
  end
end
