# frozen_string_literal: true

require "json"

module Reanimator
  # What Reanimator has to know of a language to look after a project in it:
  # the files that show it, how its tests are named, and the commands that
  # install, test and update. Data on purpose. Everything else must hold for
  # any language, and a new one is an entry here (ADR-015).
  class Ecosystem
    # tests - names in the root directory that show there is a suite
    # lockfiles - what an update changes
    # places - variables that say where its tools keep things, and the name
    #   of the directory each gets
    # build - what can be made once for every run of the suite, if anything
    # others - files that show a project uses a tool not known here
    # setup - what the shell is told before each command. Rust's names the
    #   image's own toolchain, where a project that pins one would have it
    #   fetched, and lose it again with the container
    # quiet_retirement - how its registry tells users that a package is done
    attr_reader :key, :name, :manifests, :tests, :image, :install, :build, :setup, :test, :update, :registry, :quiet_retirement, :lockfiles

    def initialize(key:, name:, manifests:, tests:, image:, install:, test:, update:, registry:, quiet_retirement:, lockfiles:, places:, build: nil, others: {}, setup: nil)
      @key = key
      @name = name
      @manifests = manifests
      @tests = tests
      @image = image
      @install = install
      @build = build
      @test = test
      @update = update
      @registry = registry
      @quiet_retirement = quiet_retirement
      @lockfiles = lockfiles
      @places = places
      @others = others
      @setup = setup
      freeze
    end

    ALL = [
      new(key: :ruby, name: "Ruby", manifests: [/\.gemspec\z/, /\AGemfile\z/], tests: %w[test spec], image: "ruby:3.4",
        install: "bundle install", test: "bundle exec rake", update: "bundle update", registry: "RubyGems", quiet_retirement: "a last release that says so",
        lockfiles: %w[Gemfile.lock], places: {"BUNDLE_PATH" => "bundle", "BUNDLE_APP_CONFIG" => "bundle-config"}),
      new(key: :rust, name: "Rust", manifests: [/\ACargo\.toml\z/], tests: %w[tests src], image: "rust:1",
        install: "cargo fetch", build: "cargo test --workspace --no-run", test: "cargo test --workspace", update: "cargo update", registry: "crates.io", quiet_retirement: "a last release that says so",
        lockfiles: %w[Cargo.lock], places: {"CARGO_HOME" => "cargo", "CARGO_TARGET_DIR" => "target"},
        setup: 'export RUSTUP_TOOLCHAIN="$(cd / && rustup default | cut -d" " -f1)"'),
      new(key: :node, name: "TypeScript or JavaScript", manifests: [/\Apackage\.json\z/], tests: %w[test tests __tests__ spec src], image: "node:24",
        install: "if [ -f package-lock.json ] || [ -f npm-shrinkwrap.json ]; then npm ci; else npm install; fi", test: "npm test", update: "npm update", registry: "npm", quiet_retirement: "npm deprecate",
        lockfiles: %w[package-lock.json npm-shrinkwrap.json], places: {"npm_config_cache" => "npm"},
        others: {"yarn.lock" => "yarn", ".yarnrc.yml" => "yarn", "pnpm-lock.yaml" => "pnpm", "pnpm-workspace.yaml" => "pnpm", "bun.lock" => "bun", "bun.lockb" => "bun"})
    ].freeze

    # @param names [Array<String>] the files and directories in the root
    # @return [Array<Ecosystem>] every one that applies, as a project can mix them
    def self.in(names) = ALL.select { |ecosystem| ecosystem.manifest_in(names) }

    # The one a project is looked after in. A Gemfile alone can be for its site
    # or its release tools; what has a package or a suite comes before that.
    # @return [Ecosystem, nil]
    def self.main(names, package: nil)
      found = self.in(names)
      return found.first if found.size < 2 || names.any? { |name| name.match?(/\.gemspec\z|\A(?:Rakefile|\.rspec|config\.ru)\z/) }

      found.reject { |ecosystem| ecosystem.key == :ruby }.find { |ecosystem| ecosystem.suite?(names, package: package) != false } || found.first
    end

    def manifest_in(names) = names.find { |name| manifests.any? { |pattern| pattern.match?(name) } }

    # @param home [String]
    # @return [Hash{String=>String}]
    def environment(home) = @places.transform_values { |name| "#{home}/#{name}" }

    # @return [String, nil] the tool it is installed with, where that is none
    #   Reanimator can use yet
    def other_tool(names) = (@others.find { |file, _| names.include?(file) }&.last unless names.intersect?(lockfiles))

    # The name its package has, as its manifest gives it.
    # @param manifest [String, nil] the text of package.json or Cargo.toml
    def package_name(names, manifest: nil)
      case key
      when :ruby then names.grep(/\.gemspec\z/).then { |specs| specs.first.delete_suffix(".gemspec") if specs.one? }
      when :rust then manifest.to_s[/^\[package\](?:(?!^\[).)*?^name\s*=\s*"([^"]+)"/m, 1]
      when :node then described(manifest)["name"]&.to_s
      end
    rescue JSON::ParserError, TypeError
      nil
    end

    # What npm writes into a new package, which fails and tests nothing.
    PLACEHOLDER = /no test specified/

    # Whether a suite is there to be seen: true, false, or nil where only a
    # run could tell (Rust keeps tests inside the source).
    # @param package [String, nil] the text of package.json
    def suite?(names, package: nil)
      return names.intersect?(%w[tests]) || nil if key == :rust
      return names.intersect?(tests) unless key == :node

      script = described(package).then { |data| data["scripts"].is_a?(Hash) ? data["scripts"]["test"] : nil }.to_s
      !script.strip.empty? && !script.match?(PLACEHOLDER)
    rescue JSON::ParserError, TypeError
      nil
    end

    private

    def described(package)
      data = JSON.parse(package.to_s)
      data.is_a?(Hash) ? data : raise(JSON::ParserError, "no mapping")
    end
  end
end
