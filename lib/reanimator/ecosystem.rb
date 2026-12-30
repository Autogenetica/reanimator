# frozen_string_literal: true

require "json"

module Reanimator
  # What Reanimator has to know of a language to look after a project in it:
  # the files that show it, how its tests are named, and the commands that
  # install, test and update. Data on purpose. Everything else must hold for
  # any language, and a new one is an entry here (ADR-015).
  class Ecosystem
    # tests - names in the root directory that show there is a suite
    # quiet_retirement - how its registry tells users that a package is done
    attr_reader :key, :name, :manifests, :tests, :image, :install, :test, :update, :registry, :quiet_retirement

    def initialize(key:, name:, manifests:, tests:, image:, install:, test:, update:, registry:, quiet_retirement:)
      @key = key
      @name = name
      @manifests = manifests
      @tests = tests
      @image = image
      @install = install
      @test = test
      @update = update
      @registry = registry
      @quiet_retirement = quiet_retirement
      freeze
    end

    ALL = [
      new(key: :ruby, name: "Ruby", manifests: [/\.gemspec\z/, /\AGemfile\z/], tests: %w[test spec], image: "ruby",
        install: "bundle install", test: "bundle exec rake", update: "bundle update", registry: "RubyGems", quiet_retirement: "a last release that says so"),
      new(key: :rust, name: "Rust", manifests: [/\ACargo\.toml\z/], tests: %w[tests src], image: "rust",
        install: "cargo fetch", test: "cargo test", update: "cargo update", registry: "crates.io", quiet_retirement: "a last release that says so"),
      new(key: :node, name: "TypeScript or JavaScript", manifests: [/\Apackage\.json\z/], tests: %w[test tests __tests__ spec src], image: "node",
        install: "npm ci", test: "npm test", update: "npm update", registry: "npm", quiet_retirement: "npm deprecate")
    ].freeze

    # @param names [Array<String>] the files and directories in the root
    # @return [Array<Ecosystem>] every one that applies, as a project can mix them
    def self.in(names) = ALL.select { |ecosystem| ecosystem.manifest_in(names) }

    def manifest_in(names) = names.find { |name| manifests.any? { |pattern| pattern.match?(name) } }

    # What npm writes into a new package, which fails and tests nothing.
    PLACEHOLDER = /no test specified/

    # Whether a suite is there to be seen: true, false, or nil where only a
    # run could tell (Rust keeps tests inside the source).
    # @param package [String, nil] the text of package.json
    def suite?(names, package: nil)
      return names.intersect?(%w[tests]) || nil if key == :rust
      return names.intersect?(tests) unless key == :node

      script = JSON.parse(package.to_s).dig("scripts", "test").to_s
      !script.strip.empty? && !script.match?(PLACEHOLDER)
    rescue JSON::ParserError, TypeError
      nil
    end
  end
end
