# frozen_string_literal: true

require "json"
require "open3"

module Reanimator
  # A repository as GitHub describes it, read through the user's own `gh`: one
  # query, no clone, and nothing of the repository run. What cannot be read is
  # nil, and never taken for zero.
  class GitHubRepository
    NAME = %r{\A(?:https://github\.com/)?([A-Za-z0-9][A-Za-z0-9-]*)/([\w.-]+?)(?:\.git)?/?\z}

    QUERY = <<~GRAPHQL
      query($owner: String!, $name: String!) {
        repository(owner: $owner, name: $name) {
          nameWithOwner description isArchived isFork viewerPermission stargazerCount
          licenseInfo { spdxId }
          issues(states: OPEN) { totalCount }
          pullRequests(states: OPEN, first: 1, orderBy: {field: CREATED_AT, direction: ASC}) { totalCount nodes { createdAt } }
          latestRelease { tagName publishedAt }
          defaultBranchRef { name target { ... on Commit {
            statusCheckRollup { state }
            history(first: 60) { nodes { committedDate author { name user { login } } } }
          } } }
          root: object(expression: "HEAD:") { ... on Tree { entries { name type } } }
          workflows: object(expression: "HEAD:.github/workflows") { ... on Tree { entries { name } } }
          package: object(expression: "HEAD:package.json") { ... on Blob { text } }
        }
      }
    GRAPHQL
    # Only those who can write may ask, and an error here must not cost the rest.
    ALERTS = "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { vulnerabilityAlerts(states: OPEN) { totalCount } } }"

    # @param given [String] owner/repo, or its address on github.com
    # @raise [RepositoryError] when it is no such name, or cannot be read
    def self.find(given, gh: method(:gh))
      owner, name = given.to_s.match(NAME)&.captures
      raise RepositoryError, "#{given.inspect} is not a GitHub repository; write owner/repo." unless owner

      data = gh.call(QUERY, owner: owner, name: name)
      writable = %w[ADMIN MAINTAIN WRITE].include?(data["viewerPermission"])
      new(data, alerts: writable ? alerts(gh, owner, name) : nil)
    end

    def self.alerts(gh, owner, name)
      gh.call(ALERTS, owner: owner, name: name).dig("vulnerabilityAlerts", "totalCount")
    rescue RepositoryError
      nil
    end
    private_class_method :alerts

    # Runs the user's gh, never one that a repository could supply through PATH.
    def self.gh(query, **variables)
      tool = Git.trusted_path(Dir.pwd).map { |dir| File.join(dir, "gh") }.find { |path| File.file?(path) && File.executable?(path) }
      raise RepositoryError, "GitHub's command line, gh, was not found. Install it from https://cli.github.com, then run gh auth login." unless tool

      out, err, = Open3.capture3(tool, "api", "graphql", "-f", "query=#{query}", *variables.flat_map { |key, value| ["-f", "#{key}=#{value}"] })
      JSON.parse(out).dig("data", "repository") || raise(RepositoryError, "GitHub could not show that repository: #{err.lines.first.to_s.strip}")
    rescue JSON::ParserError
      raise RepositoryError, "gh could not reach GitHub: #{err.to_s.lines.first.to_s.strip}"
    end

    # A copy of the newest commit, with no hook or setting of the user's or the
    # project's at work: a clone runs nothing of what it brings.
    # @param into [String] a directory that does not exist yet
    def fetch(into)
      git = Git.executable(Dir.pwd) or raise RepositoryError, "git was not found."
      _, err, status = Open3.capture3({"GIT_TERMINAL_PROMPT" => "0", "GIT_LFS_SKIP_SMUDGE" => "1"}, git, "-c", "core.hooksPath=/dev/null", "-c", "protocol.file.allow=never",
        "clone", "--quiet", "--depth", "1", "--template=", "--no-recurse-submodules", "--", "https://github.com/#{full_name}.git", into)
      raise RepositoryError, "#{full_name} could not be fetched: #{err.lines.last.to_s.strip}" unless status.success?

      into
    end

    attr_reader :alerts

    def initialize(data, alerts: nil)
      @data = data
      @alerts = alerts
    end

    def full_name = @data["nameWithOwner"]
    def description = @data["description"]
    def archived? = @data["isArchived"]
    def writable? = %w[ADMIN MAINTAIN WRITE].include?(@data["viewerPermission"])
    def stars = @data["stargazerCount"]
    def license = @data.dig("licenseInfo", "spdxId")
    def open_issues = @data.dig("issues", "totalCount")
    def open_pull_requests = @data.dig("pullRequests", "totalCount")
    def oldest_pull_request = time(@data.dig("pullRequests", "nodes", 0, "createdAt"))
    def release = @data["latestRelease"]&.then { |release| [release["tagName"], time(release["publishedAt"])] }
    def files = Array(@data.dig("root", "entries")).map { |entry| entry["name"] }
    def workflows = Array(@data.dig("workflows", "entries")).map { |entry| entry["name"] }.grep(/\.ya?ml\z/)
    def package = @data.dig("package", "text")

    # @return [Symbol, nil] :success, :failure, ... of the newest commit's
    #   checks, or nil where GitHub holds none, which it drops with time
    def checks = @data.dig("defaultBranchRef", "target", "statusCheckRollup", "state")&.downcase&.to_sym

    # When a person last changed it. Bots keep a repository looking busy.
    # @return [Time, nil] nil when none of the newest commits is a person's
    def last_human_commit
      commits = Array(@data.dig("defaultBranchRef", "target", "history", "nodes"))
      time(commits.find { |commit| !bot?(commit["author"]) }&.fetch("committedDate"))
    end

    private

    def bot?(author) = [author&.dig("name"), author&.dig("user", "login")].compact.any? { |name| name.end_with?("[bot]") }

    def time(text) = text && Time.iso8601(text)
  end
end
