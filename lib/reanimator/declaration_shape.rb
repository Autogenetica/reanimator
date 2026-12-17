# frozen_string_literal: true

module Reanimator
  # Checks that the waivers and acceptance checks an owner declared in
  # .reanimator.yml have the shape the rest of the library reads them in
  # (specification sections 07 and 09). It runs where the file is read, so an
  # honest slip - `criterion:` where `target:` belongs, a number for an
  # evaluator - is a {ContractError} naming the entry and the field, not a
  # crash deep in contract resolution or, worse, a waiver or check that
  # quietly means something other than the owner intended.
  class DeclarationShape
    # Keys an owner might reasonably write where `target:` belongs. Naming the
    # one they used turns a puzzling error into a one-word fix.
    MISPLACED_TARGET_KEYS = %i[criterion check].freeze

    # @param data [Hash] the parsed contract file, with symbol keys
    def initialize(data)
      @data = data
    end

    # @raise [ContractError] naming the first malformed waiver or check
    def check!
      checks!
      waivers!
    end

    private

    attr_reader :data

    # An honest mistake in a waiver must stop the run, never be skipped: a
    # waiver that quietly applied to nothing, or to the wrong criterion, would
    # leave the owner believing a risk is accepted (or not) when it is not.
    def waivers!
      list = data[:waivers]
      return if list.nil?
      unless list.is_a?(Array)
        raise ContractError, "waivers must be a list, each entry with target: and reason:; got #{list.inspect}."
      end

      waived = {}
      list.each.with_index(1) do |waiver, number|
        unless waiver.is_a?(Hash)
          raise ContractError, "Waiver #{number} must be a mapping with target: and reason:, got #{waiver.inspect}."
        end
        waiver_target!(waiver, number)
        once!(waived, (waiver[:target] || waiver[:id]).to_s, number) do |earlier, target|
          "Waiver #{number} waives #{target}, which waiver #{earlier} already waives; keep one waiver per criterion " \
            "and change its reason or expires instead."
        end
        if waiver[:expires].is_a?(Array) || waiver[:expires].is_a?(Hash)
          shape = waiver[:expires].is_a?(Array) ? "a list" : "a mapping"
          raise ContractError, "Waiver #{number} has #{shape} for expires; give a single date such as `expires: 2030-12-31`."
        end
      end
    end

    def waiver_target!(waiver, number)
      target = waiver[:target] || waiver[:id]
      if target.nil? || target.to_s.strip.empty?
        misplaced = MISPLACED_TARGET_KEYS.find { |key| waiver.key?(key) }
        hint = misplaced ? " It says `#{misplaced}: #{shown(waiver[misplaced])}`; rename that key to `target:`." : ""
        raise ContractError, "Waiver #{number} has no target; name the acceptance criterion it waives with `target:`.#{hint}"
      end
      unless name?(target)
        raise ContractError, "Waiver #{number} has target #{target.inspect}; name the acceptance criterion it waives, such as `target: tests`."
      end
    end

    # Owner-declared checks become acceptance criteria; a field of the wrong
    # shape is refused here, with the field named, rather than surfacing later
    # as a crash or - for `required:` left blank - as a check that silently
    # stopped being required.
    def checks!
      acceptance = data[:acceptance]
      return if acceptance.nil?
      unless acceptance.is_a?(Hash)
        raise ContractError, "acceptance must be a mapping with checks: (and optionally protected_paths:), got #{acceptance.inspect}."
      end

      checks = acceptance[:checks]
      return if checks.nil?
      unless checks.is_a?(Array)
        raise ContractError, "acceptance checks must be a list, each entry with id: and run:; got #{checks.inspect}."
      end

      declared = {}
      checks.each.with_index(1) do |check, number|
        check_entry!(check, number)
        next unless check.key?(:id)

        once!(declared, check[:id].to_s, number) do |earlier, id|
          "Check #{id} is declared twice (checks #{earlier} and #{number}); a later entry would silently replace " \
            "the earlier one, so keep one."
        end
      end
    end

    def check_entry!(check, number)
      unless check.is_a?(Hash)
        raise ContractError, "Check #{number} must be a mapping with id: and run:, got #{check.inspect}."
      end
      if check.key?(:id) && !name?(check[:id])
        raise ContractError, "Check #{number} has id #{check[:id].inspect}; give it a name such as `id: smoke`."
      end

      label = "Check #{check[:id] || number}"
      if check.key?(:evaluator) && !name?(check[:evaluator])
        raise ContractError, "#{label} has evaluator #{check[:evaluator].inspect}; name one such as `evaluator: command` " \
          "(known: #{Evaluators.registry.keys.join(", ")})."
      end
      if !check[:run].nil? && !check[:run].is_a?(String)
        raise ContractError, "#{label} has run #{check[:run].inspect}; give the command as a single string such as `run: bundle exec rspec`."
      end
      if check.key?(:required) && ![true, false].include?(check[:required])
        raise ContractError, "#{label} has required #{check[:required].inspect}; use `required: true` or `required: false`."
      end
      if check.key?(:risk_class) && !name?(check[:risk_class])
        raise ContractError, "#{label} has risk_class #{check[:risk_class].inspect}; use one of " \
          "#{AcceptanceCriterion::RISK_CLASSES.join(", ")}."
      end
    end

    # Records the entry that first used a name, and refuses a second one with
    # the message the block builds from the earlier entry's number and the name.
    def once!(seen, name, number)
      raise ContractError, yield(seen[name], name) if seen.key?(name)

      seen[name] = number
    end

    def shown(value) = value.is_a?(String) ? value : value.inspect

    # A criterion, evaluator or risk-class name: text, not a number or a list.
    def name?(value) = (value.is_a?(String) || value.is_a?(Symbol)) && !value.to_s.strip.empty?
  end
end
