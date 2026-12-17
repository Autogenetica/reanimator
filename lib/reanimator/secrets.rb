# frozen_string_literal: true

module Reanimator
  # What a contract adds to the secrets hidden from executed checks
  # (ADR-010 decision 3), from `security: { secrets: { paths:, env: } }`.
  # The defaults - $HOME masked, an environment allowlist - are not listed
  # here and cannot be removed: a contract only ever adds.
  class Secrets
    attr_reader :paths, :env

    # @param declared [Hash, nil]
    def self.from(declared)
      declared ||= {}
      new(paths: Array(declared[:paths]), env: Array(declared[:env]))
    end

    def self.none = new

    def initialize(paths: [], env: [])
      @paths = paths.map(&:to_s).uniq.freeze
      @env = env.map(&:to_s).uniq.freeze
      freeze
    end

    # Declared paths as absolute host paths, a leading ~/ read as $HOME.
    # @param home [String, nil]
    def expanded_paths(home)
      paths.filter_map do |path|
        next path unless path.start_with?("~/")
        next unless home && !home.empty?

        File.join(home, path.delete_prefix("~/"))
      end
    end

    # Only confinement keeps either promise: a declared path can only be
    # hidden by it, and a dropped environment name is still readable from
    # Reanimator's own environment (/proc/<ppid>/environ, `ps eww`) by a
    # check that is not confined. Declaring either makes confinement
    # required under every posture.
    def require_confinement? = !empty?

    def empty? = paths.empty? && env.empty?

    def to_h = {paths: paths, env: env}.reject { |_, list| list.empty? }
  end
end
