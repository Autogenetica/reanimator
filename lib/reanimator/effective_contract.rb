# frozen_string_literal: true

require "digest"

module Reanimator
  # The fully resolved combination of policy layers plus accepted discoveries
  # (specification section 02): exactly what Reanimator must prove for one
  # repository. It is what the contract-review UI shows, what the baseline
  # runs, and what every run is versioned against. It knows how to render
  # itself back into a minimal, round-trippable .reanimator.yml.
  class EffectiveContract
    attr_reader :repository, :intent, :profile, :criteria, :discovery,
      :security_posture, :autonomy, :protected_paths, :waivers, :notes,
      :profile_source, :intent_confirmed, :secrets, :limits

    def initialize(repository:, intent:, profile:, criteria:, discovery:,
      security_posture:, autonomy:, protected_paths:, profile_source:,
      intent_confirmed:, waivers: [], notes: [], secrets: Secrets.none, limits: ResourceLimits.default)
      @repository = repository
      @intent = intent
      @profile = profile
      @criteria = criteria
      @discovery = discovery
      @security_posture = security_posture
      @autonomy = autonomy
      @protected_paths = protected_paths
      @waivers = waivers
      @profile_source = profile_source
      @intent_confirmed = intent_confirmed
      @notes = notes
      @secrets = secrets
      @limits = limits
    end

    # The active waiver accepting a criterion's risk, or nil. Expired waivers
    # never apply (fail closed).
    def waiver_for(criterion_id, now: Time.now)
      waivers.find { |waiver| waiver.covers?(criterion_id) && waiver.active?(now: now) }
    end

    def intent_confirmed? = @intent_confirmed

    # @return [Array<AcceptanceCriterion>] criteria whose failure blocks
    def required_criteria = criteria.select(&:required?)

    # @return [Array<AcceptanceCriterion>] non-blocking criteria
    def optional_criteria = criteria.reject(&:required?)

    # Criteria that touch verifier definitions or protected contract surfaces
    # and therefore always receive elevated review (section 09).
    def verifier_criteria = criteria.select(&:elevated?)

    # A short, stable fingerprint of the materialized contract, so each run can
    # be attributed to the exact policy it was measured against (section 17:
    # "version the effective contract used for each run").
    def policy_version
      @policy_version ||= "#{profile.id}@#{Digest::SHA256.hexdigest(canonical.to_s)[0, 12]}"
    end

    # The minimal, owner-facing declaration. This is the target for ordinary
    # configuration (section 05): one lifecycle decision and one profile.
    # Refuses a contract read in part: an exported profile outranks inference
    # from then on, so a crash must not be written down as the contract.
    def to_minimal_hash
      discovery.ensure_complete!("exported")
      {version: ContractFile::CURRENT_VERSION, intent: intent.to_sym, profile: profile.id}
    end

    # The fuller contract hash used for advanced export. Must round-trip
    # through {ContractFile} without semantic loss (section 07).
    def to_contract_hash
      to_minimal_hash.merge(
        acceptance: {
          checks: criteria.map { |c| c.to_h.slice(:id, :evaluator, :run, :target, :required).compact }
        },
        security: security,
        autonomy: autonomy,
        protected_paths: protected_paths
      )
    end

    def to_h
      {
        repository: repository.full_name,
        intent: intent.to_sym,
        intent_confirmed: intent_confirmed?,
        profile: profile.id,
        profile_source: profile_source,
        security_posture: security_posture.to_sym,
        autonomy: autonomy,
        protected_paths: protected_paths,
        policy_version: policy_version,
        criteria: criteria.map(&:to_h),
        notes: notes
      }
    end

    private

    # The posture, and what the contract adds to hide or changes in the
    # limits - only when it declares them, so an ordinary export stays small.
    def security
      declared = {secrets: secrets.to_h, limits: limits.declared}.reject { |_, value| value.empty? }
      {posture: security_posture.to_sym, **declared}
    end

    # The subset that defines the contract's identity for fingerprinting.
    def canonical
      {
        intent: intent.to_sym,
        profile: profile.id,
        posture: security_posture.to_sym,
        autonomy: autonomy,
        protected: protected_paths.sort,
        criteria: criteria.map { |c| [c.id, c.evaluator, c.run, c.required] }.sort_by(&:first),
        waivers: waivers.map { |w| [w.target, w.expires&.iso8601] }.sort_by(&:first)
      }.merge(confinement_canonical)
    end

    # Hidden secrets and changed limits are policy, so they change the
    # fingerprint; a contract that declares neither keeps the one it had.
    def confinement_canonical
      {secrets: secrets.to_h, limits: limits.declared}.reject { |_, value| value.empty? }
    end
  end
end
