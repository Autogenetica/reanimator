# frozen_string_literal: true

module Reanimator
  # A timestamped, read-only measurement of a repository's current obligations
  # and pre-existing failures (specification sections 02 and 14). A baseline is
  # the organism measured before any operation: it separates verified claims,
  # failed claims, missing evidence, and skipped boundaries, and it carries the
  # policy version it was measured against so later runs can detect genuine
  # improvement or regression rather than noise.
  class Baseline
    # The intents that can read Alive, and so the only ones told what keeps
    # them from it (ADR-013).
    ALIVE_INTENTS = %i[maintain incubate].freeze

    attr_reader :contract, :results, :state, :generated_at, :executed, :boundary

    # @param boundary [ExecutionBoundary, nil] what held execution in - the
    #   network rule, confinement, environment and limits; nil when execution
    #   was never requested
    # @param execution_requested [Boolean] whether the run asked to execute,
    #   whether or not it was allowed to
    def initialize(contract:, results:, state:, generated_at:, executed:, boundary: nil, execution_requested: executed)
      @contract = contract
      @results = results
      @state = state
      @generated_at = generated_at
      @executed = executed
      @boundary = boundary
      @execution_requested = execution_requested
    end

    # Whether the run asked to execute and nothing ran - configuration
    # disallowed it, or what the posture requires could not be had.
    def execution_withheld? = @execution_requested && !executed?

    # @return [Boolean] whether checks actually executed, versus were planned
    def executed? = @executed

    # Whether execution was requested and refused because what the posture
    # requires - denied egress, confinement - cannot be had on this host.
    def execution_refused? = boundary&.refused? || false

    # What actually happened: an executed run says whether egress was denied,
    # whether checks were confined and under which limits, and a refused run
    # says why nothing ran.
    def mode
      return boundary.mode if boundary

      return ExecutionBoundary::DISABLED if execution_withheld?

      executed? ? "executed; how its checks were held was not recorded" : "read-only (planned)"
    end

    # How the checks of a repair were held, which has a baseline before the
    # patch and one after. They can differ on one host: a check that fails in
    # a virtual machine may run again outside it, and one that passes does not.
    # @return [String, nil]
    def self.modes(before, after)
      said = [before, after].compact.map(&:mode).uniq
      return said.first if said.size < 2

      "before the patch, #{said.first}; after it, #{said.last}"
    end

    def egress = boundary&.egress

    def confinement = boundary&.confinement

    def repository = contract.repository

    def policy_version = contract.policy_version

    # Counts of each result status, e.g. {verified: 3, missing_evidence: 1}.
    # @return [Hash{Symbol=>Integer}]
    def tally
      results.each_with_object(Hash.new(0)) { |r, h| h[r.status] += 1 }
    end

    def results_with_status(status)
      results.select { |r| r.status == status.to_sym }
    end

    # Required criteria that failed - the actionable, blocking ones.
    def failing_required
      results.select { |r| r.required? && r.failed? }
    end

    # Required criteria that are neither verified nor accepted risk - the ones
    # that genuinely still need attention (failed, missing, planned, skipped).
    def unresolved_required
      results.select { |r| r.required? && !r.verified? && !r.accepted_risk? }
    end

    # Required criteria that need a human (section 16): those a person can act
    # on (CriterionResult#actionable?). Planned and unavailable criteria keep
    # the state Unproven without failing a run - unless the run asked to
    # execute and execution was withheld, by configuration or an unenforceable
    # network rule, which is a decision someone must revisit.
    def escalations
      return unresolved_required if execution_withheld?

      unresolved_required.select(&:actionable?)
    end

    def needs_attention? = escalations.any?

    # How many unresolved required criteria sit in each status, e.g.
    # {planned: 2, unavailable: 1}.
    # @return [Hash{Symbol=>Integer}]
    def unresolved_tally = unresolved_required.map(&:status).tally

    # Advisory criteria that found a real problem - failed, missing evidence,
    # or errored. They never block, so they never fail a run, but they are
    # worth a human's eye; "nothing to check" (skipped) and "not asked to run"
    # (planned) are not problems.
    def advisories
      results.reject(&:required?).select(&:problem?)
    end

    # Escalations block; advisories are noted.
    # @return [Array<Finding>]
    def findings
      escalations.map { |r| finding(:error, r) } + advisories.map { |r| finding(:notice, r) }
    end

    # Required criteria whose failure has been explicitly waived - accepted
    # risk, kept separate from verified vitality (section 15).
    def accepted_risks
      results.select(&:accepted_risk?)
    end

    # The first required criterion that failed, or nil - the natural repair
    # target. Callers ask the baseline rather than digging through #results.
    def first_failing_required_criterion
      failing_required.first&.criterion
    end

    # The result for a criterion id, or nil.
    def result_for(criterion_id)
      results.find { |r| r.criterion.id == criterion_id }
    end

    # Ids of required criteria that are verified - the set a later run must not
    # regress from.
    def verified_required_ids
      results.select { |r| r.required? && r.verified? }.map { |r| r.criterion.id }
    end

    # Whether the contract required anything at all.
    def nothing_required? = results.none?(&:required?)

    # Why the baseline is Unproven when no required check is failing or
    # waiting on evidence: nothing in it proves the code works (ADR-013).
    # Every surface that explains the state uses this one sentence; nil when
    # the state needs no such explanation.
    #
    # A contract with no check that runs the code is told so even while other
    # findings are open - a shallow clone's history, a missing README - or
    # fixing those would only reveal, a run later, that it can never be Alive.
    def proof_gap
      return unless ALIVE_INTENTS.include?(contract.intent.to_sym)

      if no_code_check?
        "No required check runs the code, so nothing here proves the repository works."
      elsif state.to_sym == :unproven && unresolved_required.empty?
        # Nothing is unresolved and none verified, so every one is waived.
        "Every required check of the code is waived, and accepted risk is not evidence."
      end
    end

    # Whether no required check of the code exists at all - the case an owner
    # fixes by declaring one.
    def no_code_check? = results.none?(&:tests_the_code?)

    # The required criteria the Verified Vitality Rate is measured over.
    # Accepted risk is deliberately excluded so it is reported separately
    # rather than counted as a failure (section 15).
    def rated_required
      results.select { |r| r.required? && !r.accepted_risk? }
    end

    # Verified Vitality Rate for active (required) obligations - the headline
    # dashboard metric from section 15, kept separate from accepted risk.
    # @return [Float, nil] 0.0..1.0, or nil when nothing is left to rate -
    #   a rate over no obligations is not 100% (ADR-013)
    def verified_vitality_rate
      rated = rated_required
      return if rated.empty?

      rated.count(&:verified?).to_f / rated.size
    end

    # A repository is proven when it is Alive with no failed or unproven
    # required criteria.
    def proven? = state.alive?

    def finding(level, result)
      Finding.new(level, "#{repository.full_name} #{result.criterion.id}",
        [result.criterion.claim, result.detail].compact.join(" — "))
    end
    private :finding

    def to_h
      {
        repository: repository.full_name,
        state: state.to_sym,
        executed: executed? && !boundary&.all_left_out?,
        mode: mode,
        egress: egress&.mode,
        confinement: boundary&.held,
        generated_at: generated_at.iso8601,
        policy_version: policy_version,
        verified_vitality_rate: verified_vitality_rate&.round(3),
        tally: tally,
        results: results.map(&:to_h)
      }
    end
  end
end
