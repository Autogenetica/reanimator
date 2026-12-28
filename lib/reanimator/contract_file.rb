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
      unless raw.is_a?(Hash)
        shape = raw.is_a?(Array) ? "a list" : raw.inspect
        raise ContractError, "#{filename} must be a mapping of settings such as `intent: maintain`, got #{shape}."
      end
      new(raw, source_path: full)
    rescue Psych::SyntaxError => e
      raise ContractError, "#{filename} is not valid YAML: #{e.message}"
    rescue Psych::DisallowedClass => e
      raise ContractError, disallowed_class_message(full, filename, e)
    rescue ArgumentError, EncodingError => e
      raise ContractError, "#{filename} could not be read (#{e.message}); save it as UTF-8 text."
    rescue SystemCallError => e
      raise ContractError, "#{filename} could not be read: #{e.message}"
    rescue Psych::BadAlias
      raise ContractError, "#{filename} uses a YAML alias; write each value out in full, since anchors and aliases are not read."
    end

    # safe_load refuses Ruby-specific values. The commonest is a symbol, which
    # Ruby habit makes easy to write (`evaluator: :command`); the error Psych
    # raises does not say which value it was, so find it in the document.
    def self.disallowed_class_message(full, filename, error)
      symbol = Psych.parse_file(full).each.find do |node|
        node.is_a?(Psych::Nodes::Scalar) && node.plain && node.value.match?(/\A:./)
      end
      if symbol
        "#{filename} uses a Ruby symbol (#{symbol.value}) on line #{symbol.start_line + 1}; " \
          "#{plain_string_hint(symbol.value)}"
      else
        "#{filename} asks YAML to build a Ruby object (#{error.message[/class: (.+)\z/, 1]}); write plain strings, numbers, lists and mappings."
      end
    end
    private_class_method :disallowed_class_message

    # Dropping the colon makes `:command` the string `command`; a value that
    # would still start with one stays a symbol unless it is quoted.
    def self.plain_string_hint(value)
      bare = value.delete_prefix(":")
      bare.start_with?(":") ? "quote it: \"#{value}\"" : "write it as a plain string: #{bare}"
    end
    private_class_method :plain_string_hint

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
      DeclarationShape.new(data).check!
      unless version.is_a?(Integer)
        raise ContractError, "Contract version must be an integer, got #{version.inspect}."
      end
      if intent && !LifecycleIntent.valid?(intent)
        raise ContractError, "Unknown lifecycle intent #{intent.inspect} in contract."
      end
    end

    def normalize(value, path = [])
      case value
      when Hash then value.each_with_object({}) { |(k, v), h| h[key(k, path)] = normalize(v, path + [k]) }
      when Array then value.map { |v| normalize(v, path) }
      else value
      end
    end

    # YAML reads unquoted on, off, yes and no as booleans and digits as
    # numbers, so a key the owner meant as a word can arrive as neither.
    def key(name, path)
      return name.to_sym if name.is_a?(String) || name.is_a?(Symbol)

      where = path.empty? ? "at the top level" : "under #{path.join(".")}"
      raise ContractError, "Contract has the key #{name.inspect} #{where}, which YAML did not read as a name; " \
        "quote it so it stays text (YAML turns unquoted on, off, yes and no into true and false)."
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
