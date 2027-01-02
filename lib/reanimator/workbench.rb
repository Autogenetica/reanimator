# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Reanimator
  # Where a stranger's project is installed and tested. It lives in containers
  # and a Docker volume, never in a directory of this machine that its code can
  # change: what such a directory holds afterwards cannot be trusted, put back
  # or always deleted.
  #
  # It is installed once, with the network, since installing needs it and runs
  # the project's code and its dependencies'. Every run of the suite then gets
  # a container of its own without one, a fresh copy of what installing left,
  # and over it each file as it would be proposed. Files that installing added
  # stay, as they would for anyone who installs it.
  class Workbench
    INSTALL_SECONDS = 900
    TEST_SECONDS = 900

    Unavailable = ProjectContainers::Unavailable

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

    # One attempt: how far it came, and what was printed where it stopped.
    # runs - how often the suite passed, one after another.
    # lockfiles - the project's, by name, as installing left them.
    Attempt = Struct.new(:name, :stage, :output, :runs, :lockfiles) do
      def passed? = stage == :passed

      # How many tests it says it ran, those left out aside; nil when that
      # could not be read. The project's own word, as all of its output is.
      def tests = counted&.first

      # How many it says it left out. A suite that leaves tests out where it
      # runs here has shown that much less.
      def skipped = counted&.last.to_i

      private

      def counted
        text = output.to_s.gsub(COLOUR, "")
        runner = RUNNERS.find { |candidate| text.match?(candidate.ran) } or return
        lines = text.to_enum(:scan, runner.ran).map { Regexp.last_match }
        total = lines.sum { |line| line[1].to_i }
        own_lines = runner.left_out.source.start_with?("^")
        left = (own_lines ? [text] : lines.map(&:to_s)).sum { |said| said.scan(runner.left_out).flatten.sum(&:to_i) }
        [runner.alone ? total : [total - left, 0].max, left]
      end
    end

    # Many suites run in another order each time, and one that fails in one
    # order of twenty passes twice more often than not.
    REPEATS = 60
    REPEAT_SECONDS = 90

    attr_reader :source

    # @param ecosystem [Ecosystem]
    # @param test [String] the command that runs the suite
    def initialize(source, ecosystem:, test: ecosystem.test, engine: self.class.engine)
      raise Unavailable, "Running a project's tests needs Docker, or something with its command line, and none was found." unless engine

      @source = source
      @ecosystem = ecosystem
      @test = test
      @engine = engine
    end

    def self.engine = ProjectContainers.engine

    # @param prepare [String, nil] what to do to the copy before installing
    # @param repeat [Boolean] whether to run the suite again and again, up to
    #   REPEATS times or REPEAT_SECONDS, and stop at the first failure. The
    #   lockfiles then have to be what they would be proposed as.
    # @return [Attempt]
    def attempt(name, prepare: nil, repeat: false)
      ProjectContainers.open(@engine, @ecosystem) do |containers|
        containers.fill(@source)
        stopped = install(containers, name, prepare, repeat)
        next stopped if stopped

        locked = lockfiles(containers)
        next Attempt.new(name, :moved, "", 0, locked) if repeat && moved?(locked)

        as_proposed(locked) { |draft| judge(containers, name, draft, repeat, locked) }
      end
    end

    private

    # Building ahead is only for speed: what it makes is not made again for
    # every run.
    # @return [Attempt, nil] where it stopped, if it did
    def install(containers, name, prepare, repeat)
      [[:prepare, :prepare, prepare, "bridge"], [:install, :install, @ecosystem.install, "bridge"], [:test, :build, (@ecosystem.build if repeat), "none"]].each do |meaning, stage, command, network|
        next unless command

        outcome = containers.run(stage, command, network: network, seconds: INSTALL_SECONDS)
        return Attempt.new(name, meaning, outcome.out, 0) unless outcome.success?
      end
      nil
    end

    # As installing left them. One that is no plain file any more, or too
    # large, is not among them.
    def lockfiles(containers)
      kept = ProjectFiles.new(@source)
      @ecosystem.lockfiles.select { |file| kept.file?(file) }.to_h { |file| [file, containers.read(file, limit: ProjectFiles::LIMIT)] }.compact
    end

    def moved?(locked)
      kept = ProjectFiles.new(@source)
      @ecosystem.lockfiles.any? { |file| kept.file?(file) && (locked[file].nil? || kept.text(file) != locked[file]) }
    end

    # The project as it is, but for its lockfiles.
    def as_proposed(locked)
      kept = ProjectFiles.new(@source)
      return yield @source if locked.all? { |file, content| kept.text(file) == content }

      Dir.mktmpdir("reanimate-") do |place|
        draft = File.join(File.realpath(place), "draft")
        FileUtils.cp_r(@source, draft)
        locked.each { |file, content| ProjectFiles.new(draft).write(file, content) }
        yield draft
      end
    end

    # Counted here and not by the project, which can print what it likes.
    def judge(containers, name, draft, repeat, locked)
      stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + REPEAT_SECONDS
      last = nil
      (repeat ? REPEATS : 1).times do |before|
        last = judged(name, containers.run(:test, @test, draft: draft, seconds: TEST_SECONDS), before, locked)
        break if !last.passed? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > stop
      end
      last
    end

    # @param before [Integer] how often it had passed already
    def judged(name, outcome, before, locked)
      attempt = Attempt.new(name, :passed, outcome.out, before + 1, locked)
      return attempt.tap { |empty| empty.stage = :empty } if outcome.success? && attempt.tests&.zero?
      return attempt if outcome.success?

      Attempt.new(name, before.positive? ? :unsteady : :test, outcome.out, before, locked)
    end
  end
end
