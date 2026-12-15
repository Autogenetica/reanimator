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

      RepositoryState.fetch(state_key(intent, failed, unproven, required.empty?))
    end

    def state_key(intent, failed, unproven, nothing_required)
      return :retired if intent == :retire

      if failed.any?
        :at_risk
      elsif unproven.any?
        (intent == :upstream) ? :sleeping : :unproven
      else
        proven_state(intent, nothing_required)
      end
    end

    # State for a repository whose required criteria are all verified. Alive
    # has to be earned, and a contract that requires nothing has earned
    # nothing: every one of its zero checks passing proves no claim. The
    # Sleeping intents are untouched, because Sleeping reports what the owner
    # chose rather than evidence that the code works.
    def proven_state(intent, nothing_required)
      case intent
      when :maintain, :incubate then nothing_required ? :unproven : :alive
      else :sleeping # monitor, preserve, upstream, ignore
      end
    end
  end
end
