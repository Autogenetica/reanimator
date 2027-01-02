# frozen_string_literal: true

require "time"

module Reanimator
  # What can be said of a project before anything of it is run: whether anyone
  # is still at work, whether there is proof to start from, and what waits.
  # Whether it still works is a question for a run, and is said to be open.
  class FirstLook
    QUIET_AFTER = 180 * 86_400
    YEAR = 365.25 * 86_400

    attr_reader :repository, :now, :published, :registry

    # @param published [PublishedPackage, nil] what its users can install
    # @param registry [Symbol] :asked, :unreachable, or :private where its name
    #   was not for a registry to hear
    def initialize(repository, published: nil, registry: :asked, now: Time.now)
      @repository = repository
      @published = published
      @registry = registry
      @now = now
    end

    # With what the registry says, which takes one more question each.
    def self.at(repository)
      return new(repository, registry: :private) if repository.private?

      ecosystem = Ecosystem.main(repository.files, package: repository.package) or return new(repository)
      name = ecosystem.package_name(repository.files, manifest: (ecosystem.key == :rust) ? repository.crate : repository.package)
      new(repository, published: PublishedPackage.of(ecosystem, name, same: ->(other) { GitHubRepository.same?(other, repository.full_name) }))
    rescue PublishedPackage::Unreachable
      new(repository, registry: :unreachable)
    end

    # @return [Integer] changes that its users have not been given
    def unreleased = published ? repository.commits_since(published.published_at) : 0

    def ecosystems = Ecosystem.in(repository.files)

    # @return [Ecosystem, nil] the one whose suite is run
    def ecosystem = Ecosystem.main(repository.files, package: repository.package)

    # @return [Symbol] :active, :quiet, :archived, or :unknown
    def activity
      return :archived if repository.archived?
      return :unknown unless repository.last_human_commit

      (age(repository.last_human_commit) > QUIET_AFTER) ? :quiet : :active
    end

    # @return [Boolean, nil] whether there is a suite, nil when unseen
    def suite?
      ecosystem&.suite?(repository.files, package: repository.package)
    end

    # Where tests were looked for, when none were seen.
    def without_tests = "no tests were seen #{searched}"

    def searched = (ecosystem&.key == :node) ? "in the scripts of its package.json" : "in its root folder"

    # @return [String, nil] what installs it, where Reanimator cannot use that
    def other_tool = ecosystem&.other_tool(repository.files)

    def submodules? = repository.files.include?(".gitmodules")

    # What stands between this project and a repair that can be proven.
    # @return [Array<String>]
    def obstacles
      [
        ("no language Reanimator knows yet was found in its root folder" if ecosystems.empty?),
        ("#{without_tests}; without any, the first job is to write some that pin what it does today" if ecosystems.any? && suite? == false),
        ("it is installed with #{other_tool}, which Reanimator cannot use yet" if other_tool),
        ("it has submodules, which are not fetched yet" if submodules?),
        ("it has no licence, so others may not fork and fix it" unless repository.license),
        ("it is archived, and has to be unarchived first" if repository.archived?)
      ].compact
    end

    # What to offer first, among what can be done; the owner decides.
    def suggested = CarePath::ALL.find(&:built?)

    def age(time) = now - time
  end
end
