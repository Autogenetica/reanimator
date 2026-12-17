# frozen_string_literal: true

require "date"
require "time"

module Reanimator
  # Checks that the settings, waivers and acceptance checks an owner declared
  # in .reanimator.yml have the shape the rest of the library reads them in
  # (specification sections 07 and 09). It runs where the file is read, so an
  # honest slip - `criterion:` where `target:` belongs, a number for an
  # evaluator - is a {ContractError} naming the entry and the field, not a
  # crash deep in contract resolution or, worse, a waiver or check that
  # quietly means something other than the owner intended.
  class DeclarationShape
    # Keys an owner might reasonably write where `target:` belongs. Naming the
    # one they used turns a puzzling error into a one-word fix.
    MISPLACED_TARGET_KEYS = %i[criterion check].freeze

    # Top-level sections read as mappings of settings. `acceptance` and
    # `waivers` have their own, closer checks below.
    SECTIONS = %i[security autonomy agents upgrades notifications family].freeze

    # Example values for the settings read as names, used in the messages.
    EXAMPLES = {intent: "maintain", profile: "ruby-gem"}.freeze

    # A date as YAML writes one; anything else that parses as a date - a month
    # name, a bare number - is a guess, and a guess could land in the future.
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

    # A name a shell can export.
    ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/

    # @param data [Hash] the parsed contract file, with symbol keys
    def initialize(data)
      @data = data
    end

    # @raise [ContractError] naming the first malformed waiver or check
    def check!
      settings!
      secrets!
      limits!
      checks!
      waivers!
    end

    private

    attr_reader :data

    # The top-level settings: intent and profile are names, and each section
    # is a mapping whose values are read as names where the resolver reads
    # them that way, so a slip is named here instead of crashing there.
    def settings!
      EXAMPLES.each do |key, example|
        value = data[key]
        next if value.nil? || name?(value)

        raise ContractError, "#{key} is #{value.inspect}; name one such as `#{key}: #{example}`."
      end
      SECTIONS.each do |section|
        value = data[section]
        next if value.nil? || value.is_a?(Hash)

        raise ContractError, "#{section} must be a mapping such as `security: {posture: strict}`, got #{value.inspect}." if section == :security
        raise ContractError, "#{section} must be a mapping of settings, got #{value.inspect}."
      end
      section_names!
    end

    def section_names!
      posture = data.dig(:security, :posture)
      unless posture.nil? || name?(posture)
        raise ContractError, "security posture is #{posture.inspect}; name one such as `posture: strict`."
      end
      (data[:autonomy] || {}).each do |rung, level|
        next if name?(level)

        raise ContractError, "autonomy #{rung} is #{level.inspect}; name a level such as `#{rung}: disabled`."
      end
      %i[id role].each do |key|
        value = data.dig(:family, key)
        next if value.nil? || name?(value)

        raise ContractError, "family #{key} is #{value.inspect}; give it a name such as `#{key}: #{(key == :id) ? "widgets" : "member"}`."
      end
    end

    # Secrets the owner hides from executed checks (ADR-010 decision 3). A
    # path that is neither absolute nor under ~/ would be read against some
    # directory nobody chose, and a mask that silently covered nothing is
    # worse than an error.
    def secrets!
      secrets = data.dig(:security, :secrets)
      return if secrets.nil?
      unless secrets.is_a?(Hash)
        raise ContractError, "security secrets must be a mapping such as `secrets: {paths: [~/.aws], env: [AWS_PROFILE]}`, got #{secrets.inspect}."
      end

      unknown = secrets.keys - %i[paths env]
      raise ContractError, "security secrets has #{unknown.first}; it takes paths: and env:." if unknown.any?

      list!(secrets[:paths], "security secrets paths", "~/.aws") do |path|
        next if name?(path) && path != "/" && path.start_with?("/", "~/")

        "security secrets path #{path.inspect} is not a path it can hide; give an absolute path or one under ~/, such as `~/.aws`."
      end
      list!(secrets[:env], "security secrets env", "AWS_PROFILE") do |name|
        next if name.is_a?(String) && name.match?(ENV_NAME)

        "security secrets env #{name.inspect} is not an environment variable name; write one such as `AWS_PROFILE`."
      end
    end

    # Per-check resource limits (ADR-010 decision 4): whole positive numbers
    # under known names. The floor's caps are applied where the contract is
    # resolved, so a value above one is cut and noted rather than refused.
    def limits!
      limits = data.dig(:security, :limits)
      return if limits.nil?
      unless limits.is_a?(Hash)
        raise ContractError, "security limits must be a mapping such as `limits: {memory_mb: 2048}`, got #{limits.inspect}."
      end

      limits.each do |key, value|
        unless ResourceLimits::KEYS.include?(key)
          raise ContractError, "security limits has #{key}; known limits are #{ResourceLimits::KEYS.join(", ")}."
        end
        next if value.is_a?(Integer) && value.positive?

        raise ContractError, "security limits #{key} is #{value.inspect}; give a whole number above zero, such as `#{key}: #{ResourceLimits::DEFAULTS[key]}`."
      end
    end

    # A list whose entries the block judges, returning a message for a bad one.
    def list!(list, label, example)
      return if list.nil?
      raise ContractError, "#{label} must be a list such as `[#{example}]`, got #{list.inspect}." unless list.is_a?(Array)

      list.each do |entry|
        message = yield(entry)
        raise ContractError, message if message
      end
    end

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
        unless date?(waiver[:expires])
          raise ContractError, "Waiver #{number} has expires #{shown(waiver[:expires])}, which is not a date; " \
            "give one such as `expires: 2030-12-31`."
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

      protected_paths!(acceptance[:protected_paths])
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

    # Paths the owner adds to the safety floor's protected list: one path, or
    # a list of them, each a non-blank string.
    def protected_paths!(paths)
      return if paths.nil? || name?(paths)
      raise ContractError, "acceptance protected_paths must be a list of paths, got #{paths.inspect}." unless paths.is_a?(Array)

      paths.each do |path|
        raise ContractError, "acceptance protected path #{path.inspect} is not a path; write it as text such as `config/secrets.yml`." unless name?(path)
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
      # A blank command runs nothing and exits 0, which would read as proof.
      if check[:run].is_a?(String) && check[:run].strip.empty?
        raise ContractError, "#{label} has a blank run; give the command it runs, or leave `run:` out."
      end
      if check.key?(:target) && !name?(check[:target])
        raise ContractError, "#{label} has target #{check[:target].inspect}; give it as one name or path, such as `target: /up`."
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

    # YAML hands a well-written date over as a Date or Time; a string is
    # accepted only as a strict ISO 8601 date or time.
    def date?(value)
      case value
      when nil, Date, Time then true
      when String then iso_date?(value) || iso_time?(value)
      else false
      end
    end

    def iso_date?(value)
      value.match?(ISO_DATE) && Date.valid_date?(*value.split("-").map(&:to_i))
    end

    def iso_time?(value)
      Time.iso8601(value)
      true
    rescue ArgumentError
      false
    end

    def shown(value) = value.is_a?(String) ? value : value.inspect

    # A criterion, evaluator or risk-class name: text, not a number or a list.
    def name?(value) = (value.is_a?(String) || value.is_a?(Symbol)) && !value.to_s.strip.empty?
  end
end
