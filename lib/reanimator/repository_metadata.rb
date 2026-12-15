# frozen_string_literal: true

module Reanimator
  # The read-only facts about a repository that exist before any detector runs
  # (specification section 04 inventory inputs): name, ownership, default
  # branch, primary language, fork status, and last activity. This object is
  # the seam between "where the repository lives" and "what it is": a local
  # working tree fills it from git today, and a GitHub inventory source can
  # fill the very same shape tomorrow without touching the rest of the system.
  class RepositoryMetadata
    attr_reader :name, :full_name, :default_branch, :primary_language,
      :last_activity, :commit_count, :commits_fetched, :topics

    def initialize(name:, full_name: nil, default_branch: nil, primary_language: nil,
      fork: false, archived: false, last_activity: nil, commit_count: nil, topics: [], has_git: false, shallow: false,
      commits_fetched: commit_count)
      @name = name
      @full_name = full_name
      @default_branch = default_branch
      @primary_language = primary_language
      @fork = fork
      @archived = archived
      @last_activity = last_activity
      @commit_count = commit_count
      @topics = topics
      @has_git = has_git
      @shallow = shallow
      @commits_fetched = commits_fetched
    end

    def fork? = @fork

    def archived? = @archived

    def has_git? = @has_git

    # Whether only part of the history was fetched. A shallow clone's commit
    # count is unknown rather than the handful that happened to be fetched;
    # #commits_fetched keeps that handful, which is still a lower bound.
    def shallow? = @shallow

    # Days since the last commit, or nil when unknown. Feeds the "old
    # unarchived repository" and "recent experiment" cohort heuristics.
    def days_since_activity(now: Time.now)
      return nil unless last_activity
      ((now - last_activity) / 86_400).floor
    end

    # Builds metadata from a local working tree. Everything is best-effort:
    # a directory that is not a git repository still yields a usable object.
    def self.from_local(root)
      has_git = Git.repository?(root)
      origin = has_git ? Git.origin_url(root) : nil
      shallow = has_git && Git.shallow?(root)
      fetched = has_git ? Git.commit_count(root) : nil
      new(
        name: File.basename(root),
        full_name: full_name_from_url(origin),
        default_branch: has_git ? Git.current_branch(root) : nil,
        primary_language: LanguageInference.call(root),
        fork: has_git && Git.upstream_remote?(root),
        archived: false,
        last_activity: has_git ? Git.last_commit_at(root) : nil,
        commit_count: shallow ? nil : fetched,
        topics: [],
        has_git: has_git,
        shallow: shallow,
        commits_fetched: fetched
      )
    end

    # Parses "owner/repo" from a git remote URL in either SSH or HTTPS form.
    def self.full_name_from_url(url)
      return nil unless url
      cleaned = url.sub(/\.git\z/, "")
      case cleaned
      when %r{[:/]([^/:]+)/([^/]+)\z}
        "#{$1}/#{$2}"
      end
    end

    def to_h
      {
        name: name, full_name: full_name, default_branch: default_branch,
        primary_language: primary_language, fork: fork?, archived: archived?,
        last_activity: last_activity&.iso8601, commit_count: commit_count, shallow: shallow?, topics: topics
      }
    end
  end
end
