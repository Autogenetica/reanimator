# frozen_string_literal: true

require "time"

module Reanimator
  # What can be said of a project before anything of it is run: whether anyone
  # is still at work, whether there is proof to start from, and what waits.
  # Whether it still works is a question for a run, and is said to be open.
  class FirstLook
    QUIET_AFTER = 180 * 86_400
    YEAR = 365.25 * 86_400

    attr_reader :repository, :now, :published

    # @param published [PublishedPackage, nil] what its users can install
    def initialize(repository, published: nil, now: Time.now)
      @repository = repository
      @published = published
      @now = now
    end

    # With what the registry says, which takes one more question each.
    def self.at(repository)
      ecosystem = Ecosystem.in(repository.files).first
      name = ecosystem&.package_name(repository.files, manifest: (ecosystem.key == :rust) ? repository.crate : repository.package)
      # The name of a private project is not for a registry to hear.
      ecosystem = nil if repository.private?
      new(repository, published: ecosystem && PublishedPackage.of(ecosystem, name, same: ->(other) { GitHubRepository.same?(other, repository.full_name) }))
    end

    # @return [Integer] changes that its users have not been given
    def unreleased = published ? repository.commits_since(published.published_at) : 0

    def ecosystems = Ecosystem.in(repository.files)

    # @return [Symbol] :active, :quiet, :archived, or :unknown
    def activity
      return :archived if repository.archived?
      return :unknown unless repository.last_human_commit

      (age(repository.last_human_commit) > QUIET_AFTER) ? :quiet : :active
    end

    # @return [Boolean, nil] whether there is a suite, nil when unseen
    def suite?
      known = ecosystems.map { |ecosystem| ecosystem.suite?(repository.files, package: repository.package) }
      return true if known.include?(true)

      known.include?(nil) ? nil : false
    end

    # What stands between this project and a repair that can be proven.
    # @return [Array<String>]
    def obstacles
      [
        ("no language Reanimator knows yet was found in its root folder" if ecosystems.empty?),
        ("it has no tests, so the first job is to write some that pin what it does today" if ecosystems.any? && suite? == false),
        ("it has no licence, so others may not fork and fix it" unless repository.license),
        ("it is archived, and has to be unarchived first" if repository.archived?)
      ].compact
    end

    # @return [CarePath] what to offer first; the owner decides
    def suggested = CarePath.fetch((activity == :active) ? :assist : :revive)

    def age(time) = now - time
  end
end
