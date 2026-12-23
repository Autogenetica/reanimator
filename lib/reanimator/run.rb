# frozen_string_literal: true

require "time"

module Reanimator
  # An immutable record of one stewardship attempt (specification section 17 run
  # ledger). A run captures its trigger, objective, policy version, agent, the
  # access it used, its evidence, and its outcome - the auditable story of what
  # Reanimator did and why. Outcomes are drawn from the section 17 vocabulary:
  # a healthy no-op, a report, a draft PR, an escalation, or a safe stop.
  class Run
    OUTCOMES = %i[no_op report draft_pr escalation safe_stop].freeze

    attr_reader :outcome, :repository, :policy_version, :trigger, :objective,
      :provider, :access, :pre_state, :post_state, :cost_usd, :proposed_change, :reason, :generated_at, :mode

    # @param mode [String, nil] how the run's checks were held ({Baseline#mode})
    def initialize(outcome:, repository:, policy_version:, trigger:, objective: nil, provider: nil,
      access: {}, pre_state: nil, post_state: nil, cost_usd: 0.0, proposed_change: nil, reason: nil, now: nil, mode: nil)
      @outcome = outcome.to_sym
      @repository = repository
      @policy_version = policy_version
      @trigger = trigger
      @objective = objective
      @provider = provider
      @access = access
      @pre_state = pre_state
      @post_state = post_state
      @cost_usd = cost_usd
      @proposed_change = proposed_change
      @reason = reason
      @mode = mode
      @generated_at = now || Time.now
      raise UnknownError, "Unknown run outcome #{outcome.inspect}." unless OUTCOMES.include?(@outcome)
    end

    # The whole slice's guarantee: repair never writes to the repository. A
    # proposed draft PR is an artifact, not a submission.
    def wrote_to_repository? = false

    # Outcomes a human must act on (section 16): a repair that did not verify,
    # an escalation, a safe stop, or a verified draft waiting to be submitted.
    # Only a healthy no-op needs nobody.
    def needs_attention? = outcome != :no_op

    # A draft PR needs a human too: a verified change exists only as this run's
    # output until someone submits or reviews it.
    DRAFT_WAITING = "A verified repair was proposed and is waiting for a human to submit or review it."

    # @return [Array<Finding>]
    def findings
      return [] unless needs_attention?

      [Finding.new(:error, "#{repository.full_name} #{outcome.to_s.tr("_", " ").upcase}", reason || DRAFT_WAITING)]
    end

    def to_h
      {
        outcome: outcome, repository: repository.full_name, policy_version: policy_version,
        trigger: trigger, mode: mode, objective: objective&.id, provider: provider, access: access,
        pre_state: pre_state, post_state: post_state, cost_usd: cost_usd,
        reason: reason, proposed_change: proposed_change&.to_h, generated_at: generated_at.iso8601
      }.compact
    end
  end
end
