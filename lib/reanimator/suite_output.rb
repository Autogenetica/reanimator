# frozen_string_literal: true

module Reanimator
  # What a suite's output says of how much it ran. The project's own word, as
  # all of its output is.
  class SuiteOutput
    # How each runner says what it ran: the line, and what was left out or, where
    # those are not in the number, failed; on that line, or on one of its own.
    # A suite can use several, one after another, and all that speak count.
    # alone - whether the number leaves out what was left out
    Runner = Struct.new(:ran, :left_out, :alone, :failed)
    RUNNERS = [
      Runner.new(/^.*\btest result: \w+\. (\d+) passed; \d+ failed.*$/, /(\d+) ignored/, true, /(\d+) failed/),
      Runner.new(/^ *Summary .*?(\d+) tests? run:.*$/, /(\d+) skipped/, true),
      Runner.new(/^(\d+) (?:examples?|specs?), .*$/, /(\d+) pending/, false),
      Runner.new(/^(\d+) (?:runs|tests), .*$/, /(\d+) (?:skips|pendings|omissions)/, false),
      Runner.new(/^Tests: .*?(\d+) total.*$/, /(\d+) (?:skipped|todo)/, false),
      Runner.new(/^ *Tests  .*\((\d+)\).*$/, /(\d+) (?:skipped|todo)/, false),
      Runner.new(/^(?:#|ℹ) tests (\d+)$/, /^(?:#|ℹ) (?:skipped|todo) (\d+)$/, false),
      Runner.new(/^ *(\d+) passing\b.*$/, /^ *(\d+) pending$/, true, /^ *(\d+) failing$/),
      Runner.new(/^(\d+) scenarios?\b.*$/, /(\d+) (?:skipped|pending|undefined)/, false)
    ].freeze
    # What they say, some with success, when there was nothing to run.
    NOTHING = /^ *No tests? (?:files )?found\b|^ *No specs found\b|^make(?:\[\d+\])?: ['`](?:test|tests|check|spec)' is up to date/
    COLOUR = /\e\[[\d;]*m/

    def initialize(text) = @text = text.to_s.gsub(COLOUR, "")

    # @return [Integer, nil] tests run, those left out aside; nil when that
    #   could not be read
    def ran = counted&.first

    # @return [Integer] a suite that leaves tests out where it runs here has
    #   shown that much less
    def left_out = counted&.last.to_i

    private

    def counted
      spoke = RUNNERS.filter_map { |runner| count(runner) }
      return ([0, 0] if @text.match?(NOTHING)) if spoke.empty?

      spoke.transpose.map(&:sum)
    end

    # @return [Array(Integer, Integer), nil] tests run and left out, if it spoke
    def count(runner)
      lines = @text.to_enum(:scan, runner.ran).map { Regexp.last_match }
      return if lines.empty?

      total = lines.sum { |line| line[1].to_i } + sum(runner.failed, lines)
      left = sum(runner.left_out, lines)
      [runner.alone ? total : [total - left, 0].max, left]
    end

    def sum(pattern, lines)
      return 0 unless pattern

      (pattern.source.start_with?("^") ? [@text] : lines.map(&:to_s)).sum { |said| said.scan(pattern).flatten.sum(&:to_i) }
    end
  end
end
