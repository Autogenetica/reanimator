# frozen_string_literal: true

require "yaml"
require "date"

module Reanimator
  # Reads and writes the optional, repository-owned .reanimator.yml
  # (specification section 07). The target for ordinary configuration is tiny -
  # "one lifecycle decision and one reusable profile" - but the same file can
  # carry the full resolved schema for advanced owners. Export must round-trip
  # without semantic loss, so this class is the single reader and writer for
  # that format.
  class ContractFile
    CURRENT_VERSION = 1

    # @return [Hash] the parsed document with symbol keys
    attr_reader :data
    # @return [String, nil] path the document was loaded from
    attr_reader :source_path

    def initialize(data, source_path: nil)
      @data = normalize(data)
      @source_path = source_path
      validate!
    end

    # Loads the contract file from a repository root, or returns nil when the
    # owner has not committed one (the common, YAML-free case).
    #
    # @param root [String]
    # @param filename [String]
    # @return [ContractFile, nil]
    def self.load(root, filename = Reanimator.configuration.contract_filename)
      full = File.join(root, filename)
      Containment.ensure_inside!(root, full, filename)
      return nil unless File.file?(full)

      # Date/Time are permitted so a waiver's `expires:` can be a bare date
      # literal; no other non-primitive classes are allowed to load.
      raw = YAML.safe_load_file(full, permitted_classes: [Date, Time], aliases: false) || {}
      new(raw, source_path: full)
    rescue Psych::SyntaxError => e
      raise ContractError, "#{filename} is not valid YAML: #{e.message}"
    end

    # Serializes a contract hash (typically {EffectiveContract#to_contract_hash})
    # back to YAML. Keys are stringified and ordered for a stable, diff-friendly
    # export.
    #
    # @param hash [Hash]
    # @return [String]
    def self.dump(hash)
      YAML.dump(stringify(hash)).sub(/\A---\n/, "")
    end

    def version = data.fetch(:version, CURRENT_VERSION)

    # @return [Symbol, nil]
    def intent
      value = data[:intent]
      value&.to_sym
    end

    # @return [Symbol, nil]
    def profile
      value = data[:profile]
      value&.to_sym
    end

    def agents = data[:agents] || {}

    def acceptance = data[:acceptance] || {}

    def security = data[:security] || {}

    def autonomy = data[:autonomy] || {}

    def upgrades = data[:upgrades] || {}

    def notifications = data[:notifications] || {}

    def waivers = data[:waivers] || []

    def family = data[:family]

    def to_yaml = ContractFile.dump(data)

    private

    def validate!
      unless version.is_a?(Integer)
        raise ContractError, "Contract version must be an integer, got #{version.inspect}."
      end
      if intent && !LifecycleIntent.valid?(intent)
        raise ContractError, "Unknown lifecycle intent #{intent.inspect} in contract."
      end
      validate_checks!
      validate_waivers!
    end

    # Keys an owner might reasonably write where `target:` belongs. Naming the
    # one they used turns a puzzling error into a one-word fix.
    MISPLACED_TARGET_KEYS = %i[criterion check].freeze

    # An honest mistake in a waiver must stop the run, never be skipped: a
    # waiver that quietly applied to nothing, or to the wrong criterion, would
    # leave the owner believing a risk is accepted (or not) when it is not.
    def validate_waivers!
      list = data[:waivers]
      return if list.nil?
      unless list.is_a?(Array)
        raise ContractError, "waivers must be a list, each entry with target: and reason:; got #{list.inspect}."
      end

      list.each.with_index(1) do |waiver, number|
        unless waiver.is_a?(Hash)
          raise ContractError, "Waiver #{number} must be a mapping with target: and reason:, got #{waiver.inspect}."
        end
        validate_waiver_target!(waiver, number)
        if waiver[:expires].is_a?(Array) || waiver[:expires].is_a?(Hash)
          shape = waiver[:expires].is_a?(Array) ? "a list" : "a mapping"
          raise ContractError, "Waiver #{number} has #{shape} for expires; give a single date such as `expires: 2030-12-31`."
        end
      end
    end

    def validate_waiver_target!(waiver, number)
      target = waiver[:target] || waiver[:id]
      if target.nil? || target.to_s.strip.empty?
        misplaced = MISPLACED_TARGET_KEYS.find { |key| waiver.key?(key) }
        hint = misplaced ? " It says `#{misplaced}: #{waiver[misplaced]}`; rename that key to `target:`." : ""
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
    def validate_checks!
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

      checks.each.with_index(1) { |check, number| validate_check!(check, number) }
    end

    def validate_check!(check, number)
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

    # A criterion, evaluator or risk-class name: text, not a number or a list.
    def name?(value) = (value.is_a?(String) || value.is_a?(Symbol)) && !value.to_s.strip.empty?

    def normalize(value)
      case value
      when Hash then value.each_with_object({}) { |(k, v), h| h[k.to_sym] = normalize(v) }
      when Array then value.map { |v| normalize(v) }
      else value
      end
    end

    def self.stringify(value)
      case value
      when Hash then value.each_with_object({}) { |(k, v), h| h[k.to_s] = stringify(v) }
      when Array then value.map { |v| stringify(v) }
      when Symbol then value.to_s
      else value
      end
    end
    private_class_method :stringify
  end
end
