# frozen_string_literal: true

module Reanimator
  # Computes a repository's proof-of-life state from its baseline results and
  # its lifecycle intent (specification section 15). The rules encode two
  # non-negotiables: a failing required check is never green, and a claim
  # without executable evidence is Unproven rather than Alive. Intent shapes
  # the reading - a preserved artifact that proves its integrity is Sleeping,
  # not Alive, because it is intentionally not actively maintained.
  module ProofOfLife
    module_function

    # @param contract [EffectiveContract]
    # @param results [Array<CriterionResult>]
    # @return [RepositoryState]
    def assess(contract, results)
      required = results.select(&:required?)
      failed = required.select(&:failed?)
      unproven = required.select(&:unproven?)
      intent = contract.intent.to_sym

      code_proven = results.any? { |r| r.tests_the_code? && r.verified? }

      RepositoryState.fetch(state_key(intent, failed, unproven, code_proven))
    end

    def state_key(intent, failed, unproven, code_proven)
      return :retired if intent == :retire

      if failed.any?
        :at_risk
      elsif unproven.any?
        (intent == :upstream) ? :sleeping : :unproven
      else
        proven_state(intent, code_proven)
      end
    end

    # State for a repository whose required criteria are all verified or
    # waived. Alive has to be earned by at least one verified required check
    # of the code: a contract requiring nothing, requiring only security
    # controls, or whose code checks are all waived has proven no claim that
    # the code works (ADR-013). The Sleeping intents are untouched, because
    # Sleeping reports what the owner chose rather than evidence.
    def proven_state(intent, code_proven)
      case intent
      when :maintain, :incubate then code_proven ? :alive : :unproven
      else :sleeping # monitor, preserve, upstream, ignore
      end
    end
  end
end
