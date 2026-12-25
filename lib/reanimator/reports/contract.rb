# frozen_string_literal: true

module Reanimator
  module Reports
    # Renders an effective contract for review: the resolved value of every
    # decision, where it came from, and what is protected. Section 07 requires
    # the resolved value, its source, and any elevated-review surfaces to be
    # visible - this is the "minimal view" of the policy explorer.
    class Contract
      prepend Lines

      def initialize(contract)
        @contract = contract
      end

      def render
        [header, incomplete_section, autonomy_section, security_section, criteria_section,
          protected_section, notes_section].compact.join(BREAK * 2)
      end

      private

      def header
        [
          "Effective contract — #{@contract.repository.full_name}",
          "Intent:   #{@contract.intent} (#{@contract.intent_confirmed? ? "confirmed" : "provisional"})",
          "Profile:  #{@contract.profile.id} (#{@contract.profile_source}) — #{@contract.profile.summary}",
          "Policy version: #{@contract.policy_version}"
        ].join(BREAK)
      end

      # A contract built without some detector's facts may be missing
      # obligations, so the review says so before showing what it has.
      def incomplete_section
        discovery = @contract.discovery
        return if discovery.complete?

        "Read in part: #{discovery.failure_summary}. This contract may be missing obligations."
      end

      def autonomy_section
        pairs = @contract.autonomy.map { |k, v| "#{k}=#{v}" }.join("  ")
        "Autonomy: #{pairs}"
      end

      # Section 12 insists the posture is named and explained in plain language
      # rather than hidden in settings, so it gets its own block: what it is,
      # what it means, and exactly which controls it makes binding.
      def security_section
        posture = @contract.security_posture
        [
          "Security posture: #{posture}",
          "  #{posture.description}",
          "  Required: #{SecurityControl.labels(posture.required_controls)}",
          "  Advisory: #{SecurityControl.labels(posture.advisory_controls)}"
        ].join(BREAK)
      end

      def criteria_section
        lines = @contract.criteria.map do |c|
          mark = c.required? ? "*" : " "
          elevated = c.elevated? ? " [elevated review]" : ""
          how = c.run || c.evaluator
          "  #{mark} #{c.id}: #{c.claim} — #{how}#{elevated}"
        end
        (["Criteria (* = required):"] + lines).join(BREAK)
      end

      def protected_section
        (["Protected paths (elevated review to change):"] +
          @contract.protected_paths.map { |p| "  - #{p}" }).join(BREAK)
      end

      def notes_section
        return if @contract.notes.empty?

        (["Notes:"] + @contract.notes.map { |n| "  - #{n}" }).join(BREAK)
      end
    end
  end
end
