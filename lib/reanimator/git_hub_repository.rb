# frozen_string_literal: true

require "fileutils"
require "json"

module Reanimator
  # A repository as GitHub describes it, read through the user's own `gh`: one
  # query, no clone, and nothing of the repository run. What cannot be read is
  # nil, and never taken for zero.
  class GitHubRepository
    NAME = %r{\A(?:https://github\.com/)?([A-Za-z0-9][A-Za-z0-9-]*)/([\w.-]+?)(?:\.git)?/?\z}

    QUERY = <<~GRAPHQL
      query($owner: String!, $name: String!) {
        repository(owner: $owner, name: $name) {
          id nameWithOwner description isPrivate isArchived isFork viewerPermission stargazerCount
          licenseInfo { spdxId }
          issues(states: OPEN) { totalCount }
          pullRequests(states: OPEN, first: 1, orderBy: {field: CREATED_AT, direction: ASC}) { totalCount nodes { createdAt } }
          latestRelease { tagName publishedAt }
          defaultBranchRef { name target { ... on Commit {
            oid
            statusCheckRollup { state }
            history(first: 100) { nodes { committedDate messageHeadline author { name user { login } } } }
          } } }
          refs(refPrefix: "refs/heads/reanimate/", first: 20) { nodes { name } }
          proposals: pullRequests(headRefName: "#{PullRequest::BRANCH}", first: 1, orderBy: {field: CREATED_AT, direction: DESC}) { nodes { state url } }
          root: object(expression: "HEAD:") { ... on Tree { entries { name type } } }
          workflows: object(expression: "HEAD:.github/workflows") { ... on Tree { entries { name } } }
          package: object(expression: "HEAD:package.json") { ... on Blob { text } }
          crate: object(expression: "HEAD:Cargo.toml") { ... on Blob { text } }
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
      raise RepositoryError, "GitHub's answer could not be read." unless data["nameWithOwner"].is_a?(String)

      writable = %w[ADMIN MAINTAIN WRITE].include?(data["viewerPermission"])
      new(data, alerts: writable ? alerts(gh, owner, name) : nil)
    end

    def self.alerts(gh, owner, name)
      gh.call(ALERTS, owner: owner, name: name).dig("vulnerabilityAlerts", "totalCount")
    rescue RepositoryError
      nil
    end
    private_class_method :alerts

    # Changes something, with the user's own login.
    # @return [Hash]
    # @raise [RepositoryError] with what GitHub said, when it did not
    def self.mutate(query, **variables)
      out, err = Tool.run(tool, "api", "graphql", "--input", "-", input: JSON.generate(query: query, variables: variables), env: GH).to_a
      answer = read(out, err)
      raise RepositoryError, "GitHub refused: #{complaints(answer)}" if answer["errors"]
      raise RepositoryError, "GitHub's answer could not be read." unless answer["data"].is_a?(Hash)

      answer["data"]
    end

    # @return [Hash]
    def self.read(out, err)
      answer = JSON.parse(out)
      answer.is_a?(Hash) ? answer : raise(JSON::ParserError, "no mapping")
    rescue JSON::ParserError
      raise RepositoryError, out.to_s.strip.empty? ? "gh could not reach GitHub: #{err.to_s.lines.first.to_s.strip}" : "GitHub's answer could not be read."
    end

    def self.complaints(answer) = Array(answer["errors"]).map { |error| error.is_a?(Hash) ? error["message"] : error }.join("; ")
    private_class_method :read, :complaints

    # What would have gh colour its answer, add to it, or ask another host.
    GH = {"CLICOLOR_FORCE" => nil, "GH_FORCE_TTY" => nil, "GH_DEBUG" => nil, "DEBUG" => nil, "GH_HOST" => "github.com"}.freeze

    def self.tool
      Git.trusted_path(Dir.pwd).map { |dir| File.join(dir, "gh") }.find { |path| File.file?(path) && File.executable?(path) } ||
        raise(RepositoryError, "GitHub's command line, gh, was not found. Install it from https://cli.github.com, then run gh auth login.")
    end
    private_class_method :tool

    # Runs the user's gh, never one that a repository could supply through PATH.
    def self.gh(query, **variables)
      out, err = Tool.run(tool, "api", "graphql", "-f", "query=#{query}", *variables.flat_map { |key, value| ["-f", "#{key}=#{value}"] }, env: GH).to_a
      answer = read(out, err)
      found = answer["data"]["repository"] if answer["data"].is_a?(Hash) && !answer["errors"]
      return found if found.is_a?(Hash)

      raise RepositoryError, "GitHub could not show that repository: #{complaints(answer)[/.+/] || err.to_s.lines.first.to_s.strip}"
    end

    # @param given [String] owner/repo
    # @return [Boolean] whether that is this repository, now or before it was
    #   renamed or moved, which GitHub still leads on from
    def self.same?(given, full_name, gh: method(:gh))
      return true if given.casecmp?(full_name)

      owner, name = given.split("/")
      gh.call("query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { nameWithOwner } }", owner: owner, name: name)["nameWithOwner"] == full_name
    rescue RepositoryError
      false
    end

    # A copy of the newest commit, with no hook or setting of the user's or the
    # project's at work: a clone runs nothing of what it brings.
    # @param into [String] a directory that does not exist yet
    def fetch(into)
      git("clone", "--quiet", "--depth", "1", "--template=", "--origin", "origin", "--no-checkout", "--no-recurse-submodules", "--", "https://github.com/#{full_name}.git", into)
      unpack(into)
    end

    # Writes the files of a clone as the bytes that were committed, since what
    # is sent back is compared with them: no line ending, keyword or filter
    # that the project or the user asks for.
    # @return [String] the same directory
    def unpack(into)
      FileUtils.mkdir_p(File.join(into, ".git/info"))
      File.write(File.join(into, ".git/info/attributes"), "* -text -eol -ident -filter -working-tree-encoding\n")
      git("-C", into, "checkout", "--quiet", "--force", "HEAD")
      raise RepositoryError, "#{full_name} changed while it was being read; run this again." unless git("-C", into, "rev-parse", "HEAD").strip == head

      whole!(into)
      into
    end

    # A Mac's disk takes two names that differ in case, or in how an accent is
    # written, for one, so one file would be missing and nothing would say so.
    # @raise [RepositoryError]
    def whole!(into)
      committed = git("-C", into, "ls-tree", "-r", "-z", "HEAD").split("\0").reject { |entry| entry.start_with?("160000") }.map { |entry| entry.split("\t", 2).last }
      missing = committed - ProjectFiles.new(into).all
      raise RepositoryError, "this disk cannot hold #{missing.first.inspect} beside a file whose name it takes for the same, or not under that name, so nothing could be proven here." if missing.any?
    end
    private :whole!

    attr_reader :alerts

    def initialize(data, alerts: nil)
      @data = data
      @alerts = alerts
    end

    def id = @data["id"]
    def full_name = @data["nameWithOwner"]
    def default_branch = @data.dig("defaultBranchRef", "name")

    # @return [String] the commit all of this was read at
    def head = @data.dig("defaultBranchRef", "target", "oid")

    # @return [Array(Symbol, String), nil] the state and the address of the
    #   last pull request from Reanimator's branch
    def proposal = @data.dig("proposals", "nodes", 0)&.then { |found| [found["state"].to_s.downcase.to_sym, found["url"]] }

    # Whether Reanimator already has this branch there.
    def branch?(name) = Array(@data.dig("refs", "nodes")).any? { |ref| "reanimate/#{ref["name"]}" == name }
    def description = @data["description"]
    def archived? = @data["isArchived"]
    def private? = @data["isPrivate"] != false
    def writable? = %w[ADMIN MAINTAIN WRITE].include?(@data["viewerPermission"])
    def stars = @data["stargazerCount"]
    def license = @data.dig("licenseInfo", "spdxId")
    def open_issues = @data.dig("issues", "totalCount")
    def open_pull_requests = @data.dig("pullRequests", "totalCount")
    def oldest_pull_request = time(@data.dig("pullRequests", "nodes", 0, "createdAt"))
    def release = @data["latestRelease"]&.then { |release| [release["tagName"], time(release["publishedAt"])] if release["publishedAt"] }
    def files = Array(@data.dig("root", "entries")).map { |entry| entry["name"] }
    def workflows = Array(@data.dig("workflows", "entries")).map { |entry| entry["name"] }.grep(/\.ya?ml\z/)
    def package = @data.dig("package", "text")
    def crate = @data.dig("crate", "text")

    # @return [Integer, nil] how many of the newest commits came after a time,
    #   merges aside; at most as many as were asked for
    def commits_since(time) = commits.count { |commit| Time.iso8601(commit["committedDate"]) > time && !commit["messageHeadline"].to_s.start_with?("Merge ") }
    def every_commit_seen? = commits.size < 100

    # @return [Symbol, nil] :success, :failure, ... of the newest commit's
    #   checks, or nil where GitHub holds none, which it drops with time
    def checks = @data.dig("defaultBranchRef", "target", "statusCheckRollup", "state")&.downcase&.to_sym

    # When a person last changed it. Bots keep a repository looking busy.
    # @return [Time, nil] nil when none of the newest commits is a person's
    def last_human_commit
      time(commits.find { |commit| !machine?(commit["author"]) }&.fetch("committedDate"))
    end

    private

    # Git writes who cloned into the clone, and the project's own code gets to
    # read that: so there is no such log, and the name in it would be this one.
    QUIET = {**Git::NO_REPOSITORY, "GIT_TERMINAL_PROMPT" => "0", "GIT_LFS_SKIP_SMUDGE" => "1",
             "GIT_COMMITTER_NAME" => "reanimate", "GIT_COMMITTER_EMAIL" => "reanimate@localhost", "GIT_AUTHOR_NAME" => "reanimate", "GIT_AUTHOR_EMAIL" => "reanimate@localhost"}.freeze
    PLAIN = %w[core.hooksPath=/dev/null protocol.file.allow=never core.autocrlf=false core.attributesFile=/dev/null core.logAllRefUpdates=false].flat_map { |setting| ["-c", setting] }.freeze

    def git(*arguments)
      program = Git.executable(Dir.pwd) or raise RepositoryError, "git was not found."
      result = Tool.run(program, *Git::SAFE_CONFIG, *PLAIN, *arguments, env: QUIET, seconds: 600)
      return result.out if result.success?

      hint = " If you can see it on GitHub, run gh auth setup-git, so that git has your login too." if result.err.match?(/could not read Username|Authentication failed|Repository not found/i)
      raise RepositoryError, "#{full_name} could not be fetched: #{result.timed_out ? "it took too long" : result.err.lines.last.to_s.strip}.#{hint}"
    end

    def commits = Array(@data.dig("defaultBranchRef", "target", "history", "nodes"))

    # Agents that commit under a name of their own, beside the bots that say so.
    AGENTS = /\A(?:claude|copilot|codex|cursor agent|devin(?: ai)?|jules|github[ -]actions(?: bot)?)\z/i
    private_constant :AGENTS

    def machine?(author) = [author&.dig("name"), author&.dig("user", "login")].compact.any? { |name| name.end_with?("[bot]") || name.match?(AGENTS) }

    def time(text) = text && Time.iso8601(text)
  end
end
