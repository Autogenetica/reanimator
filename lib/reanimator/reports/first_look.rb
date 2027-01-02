# frozen_string_literal: true

module Reanimator
  module Reports
    # The first screen of `reanimate`: what state a project is in, and what
    # can be done with it, in words that need no knowledge of Reanimator.
    class FirstLook
      prepend Lines

      def initialize(look)
        @look = look
        @repository = look.repository
      end

      def render
        [header, "", *facts, *obstacles, "", *paths].join(BREAK)
      end

      private

      def header = "Project: #{@repository.full_name}#{" - #{@repository.description}" if @repository.description}"

      def note(path)
        return " (not built yet)" unless path.built?

        " (suggested)" if path == @look.suggested
      end

      def facts
        [
          "  Language:  #{@look.ecosystems.map(&:name).join(", ").then { |names| names.empty? ? "not recognised" : names }}",
          "  Activity:  #{activity}",
          "  Tests:     #{{true => "present", false => "none seen in its root folder", nil => "cannot tell without running it"}.fetch(@look.suite?)}",
          "  CI:        #{ci}",
          "  Release:   #{release}",
          "  Waiting:   #{waiting}",
          "  Works now: not known yet; nothing was run"
        ]
      end

      def activity
        last = @repository.last_human_commit
        said = last ? "a person last changed it #{ago(last)}" : "no change by a person among the newest commits"
        (@look.activity == :archived) ? "archived; #{said}" : said
      end

      # Files of CI services that say nothing to GitHub's own.
      ELSEWHERE = %w[.travis.yml .circleci appveyor.yml .appveyor.yml .gitlab-ci.yml azure-pipelines.yml Jenkinsfile .drone.yml].freeze
      RESULTS = {success: "passing at the newest commit", failure: "FAILING at the newest commit", error: "FAILING at the newest commit",
                 pending: "still running at the newest commit", expected: "waiting to run at the newest commit"}.freeze

      def ci
        result = RESULTS[@repository.checks]
        return result || "set up, but GitHub holds no result for the newest commit" if @repository.workflows.any?

        elsewhere = @repository.files & ELSEWHERE
        return "no GitHub workflow; #{result}, by another service" if result

        elsewhere.any? ? "no GitHub workflow; there is a #{elsewhere.join(" and a ")}" : "none seen"
      end

      def release
        published = @look.published
        return "#{@repository.release.first} on GitHub, #{ago(@repository.release.last)}#{unasked}" if !published && @repository.release
        return "none found#{unasked}" unless published

        said = "#{published.version} on #{published.registry}, #{ago(published.published_at)}"
        return said if @look.unreleased.zero?

        "#{said}; #{"at least " unless @repository.every_commit_seen?}#{Reports.count(@look.unreleased, "change")} since then NOT released"
      end

      def unasked = {unreachable: "; its registry could not be asked", private: "; no registry was asked, as it is private"}[@look.registry]

      def waiting
        parts = [Reports.count(@repository.open_issues, "issue"), Reports.count(@repository.open_pull_requests, "pull request")]
        parts[1] += " (the oldest from #{ago(@repository.oldest_pull_request)})" if @repository.oldest_pull_request
        parts << Reports.count(@repository.alerts, "security alert") if @repository.alerts
        parts.join(", ")
      end

      def obstacles = @look.obstacles.empty? ? [] : ["", "Before a repair can be proven:", *@look.obstacles.map { |obstacle| "  - #{obstacle}" }]

      def paths
        ["What do you want for it?", *CarePath::ALL.each_with_index.map { |path, index| "  #{index + 1}. #{path.title}#{note(path)}" }]
      end

      def ago(time)
        days = (@look.age(time) / 86_400).floor
        return "today" if days < 1
        return "#{Reports.count(days, "day")} ago" if days < 60
        return "#{(days / 30.4).round} months ago" if days < 700

        "#{(days / 365.25).round(1).to_s.delete_suffix(".0")} years ago"
      end
    end
  end
end
