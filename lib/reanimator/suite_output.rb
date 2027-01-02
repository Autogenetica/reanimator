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
    NOTHING = /^ *No tests? (?:files )?found\b|^ *No specs found\b|^make(?:\[\d+\])?: ['`](?:test|tests|check|spec)' is up to date|^make(?:\[\d+\])?: Nothing to be done for ['`](?:test|tests|check|spec)'/
    COLOUR = /\e\[[\d;]*m/

    def initialize(text) = @text = text.to_s.gsub(COLOUR, "")

    # @return [Integer, nil] tests run, those left out aside; nil when that
    #   could not be read
    def ran = spoken.any? ? spoken.sum { |_, ran, _| ran } : (0 if @text.match?(NOTHING))

    # @return [Integer] a suite that leaves tests out where it runs here has
    #   shown that much less
    def left_out = spoken.sum { |_, _, left| left }

    # How many ran each time a runner spoke, in order. A sum would let the
    # tests of a runner that comes later stand in for those an earlier one lost.
    # @return [Hash{Integer=>Array<Integer>}] by runner
    def counts = spoken.group_by(&:first).transform_values { |all| all.map { |_, ran, _| ran } }

    # @param before [Hash] counts of earlier runs
    # @return [Array(Integer, Integer), nil] the first count that is not met,
    #   and what came in its place
    def self.lost(before, after)
      before.each do |runner, seen|
        seen.each_with_index { |count, place| return [count, after.dig(runner, place).to_i] if after.dig(runner, place).to_i < count }
      end
      nil
    end

    # The most that was seen in each place.
    def self.most(one, other)
      one.merge(other) { |_, mine, theirs| Array.new([mine.size, theirs.size].max) { |place| [mine[place].to_i, theirs[place].to_i].max } }
    end

    # The fewest that were seen in each place, where a place that one run did
    # not reach counts as none.
    def self.least(one, other)
      (one.keys | other.keys).to_h do |runner|
        mine, theirs = one[runner].to_a, other[runner].to_a
        [runner, Array.new([mine.size, theirs.size].max) { |place| [mine[place].to_i, theirs[place].to_i].min }]
      end
    end

    private

    # @return [Array<Array(Integer, Integer, Integer)>] the runner, tests run
    #   and tests left out, each time one spoke
    def spoken
      @spoken ||= RUNNERS.each_with_index.flat_map do |runner, index|
        starts = @text.to_enum(:scan, runner.ran).map { Regexp.last_match }
        starts.each_with_index.map do |line, place|
          said = @text[line.begin(0)...(starts[place + 1]&.begin(0) || @text.length)]
          left = sum(runner.left_out, line, said)
          total = line[1].to_i + sum(runner.failed, line, said)
          [index, runner.alone ? total : [total - left, 0].max, left]
        end
      end
    end

    # @param said [String] from this line to the next of its runner
    def sum(pattern, line, said)
      return 0 unless pattern

      (pattern.source.start_with?("^") ? said : line.to_s).scan(pattern).flatten.sum(&:to_i)
    end
  end
end
