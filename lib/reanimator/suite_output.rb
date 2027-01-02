# frozen_string_literal: true

module Reanimator
  # What a suite's output says of how much it ran. The project's own word, as
  # all of its output is.
  class SuiteOutput
    # How each runner says what it ran: the line, and on it, or on lines of its
    # own, what was left out. The first that speaks counts.
    # ran - with one group: all tests, those left out among them, or only those
    #   that ran (`alone`)
    Runner = Struct.new(:ran, :left_out, :alone)
    RUNNERS = [
      Runner.new(/^.*\btest result: \w+\. (\d+) passed; \d+ failed.*$/, /(\d+) ignored/, true),
      Runner.new(/^(\d+) examples?, .*$/, /(\d+) pending/, false),
      Runner.new(/^(\d+) (?:runs|tests), .*$/, /(\d+) (?:skips|pendings|omissions)/, false),
      Runner.new(/^Tests: .*?(\d+) total.*$/, /(\d+) (?:skipped|todo)/, false),
      Runner.new(/^ *Tests  .*\((\d+)\).*$/, /(\d+) (?:skipped|todo)/, false),
      Runner.new(/^(?:#|ℹ) tests (\d+)$/, /^(?:#|ℹ) (?:skipped|todo) (\d+)$/, false),
      Runner.new(/^ *(\d+) passing\b.*$/, /^ *(\d+) pending$/, true)
    ].freeze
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
      runner = RUNNERS.find { |candidate| @text.match?(candidate.ran) } or return
      lines = @text.to_enum(:scan, runner.ran).map { Regexp.last_match }
      total = lines.sum { |line| line[1].to_i }
      own_lines = runner.left_out.source.start_with?("^")
      left = (own_lines ? [@text] : lines.map(&:to_s)).sum { |said| said.scan(runner.left_out).flatten.sum(&:to_i) }
      [runner.alone ? total : [total - left, 0].max, left]
    end
  end
end
