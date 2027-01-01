# frozen_string_literal: true

require "securerandom"
require "fileutils"
require "shellwords"
require "tmpdir"

module Reanimator
  # Where a stranger's project is installed and tested: containers that hold
  # one copy of it and nothing else of this machine, with limits on memory,
  # processors and processes. Installing needs the network, and runs the
  # project's code and its dependencies'; the tests then run without it.
  class Workbench
    LIMITS = %w[--memory 4g --cpus 4 --pids-limit 1024 --cap-drop ALL --security-opt no-new-privileges].freeze
    HOME = "/work/home"
    INSTALL_SECONDS = 900
    TEST_SECONDS = 900

    # How each runner says how many tests it ran; the first that speaks.
    COUNTS = [/\btest result: \w+\. (\d+) passed; \d+ failed/, /^(\d+) examples?, /, /^(\d+) (?:runs|tests), /, /^Tests: .*?(\d+) total/, /^(?:#|ℹ) tests (\d+)$/].freeze

    # One attempt: how far it came, and what was printed where it stopped.
    # runs - how often the suite passed, one after another.
    Attempt = Struct.new(:name, :stage, :output, :runs) do
      def passed? = stage == :passed

      # How many tests it says it ran, those left out aside; nil when it does
      # not say. The project's own word, as all of its output is.
      def tests
        text = output.to_s
        counts = COUNTS.lazy.map { |pattern| text.scan(pattern).flatten }.find(&:any?) or return
        total = counts.sum(&:to_i)
        text.match?(COUNTS.first) ? total : [total - skipped, 0].max
      end

      # How many tests the suite says it left out: RSpec's pending, Minitest's
      # skips, cargo's ignored, and skipped or todo of Node's runners. A suite
      # that leaves tests out where it runs here has shown that much less.
      def skipped = output.to_s.scan(/\b(\d+) (?:pending|skips|ignored|skipped|todo)\b|^(?:#|ℹ) (?:skipped|todo) (\d+)$/).flatten.compact.sum(&:to_i)
    end

    # Many suites run in another order each time, and one that fails in one
    # order of twenty passes twice more often than not.
    REPEATS = 60
    REPEAT_SECONDS = 90

    attr_reader :source

    # @param ecosystem [Ecosystem]
    # @param test [String] the command that runs the suite
    def initialize(source, ecosystem:, test: ecosystem.test, engine: self.class.engine)
      raise RepositoryError, "Running a project's tests needs Docker, or something with its command line, and none was found." unless engine

      @source = source
      @ecosystem = ecosystem
      @test = test
      @engine = engine
    end

    def self.engine = Git.trusted_path(Dir.pwd).map { |dir| File.join(dir, "docker") }.find { |path| File.file?(path) && File.executable?(path) }

    # Runs the suite on a copy of its own.
    # @param prepare [String, nil] what to do to the copy before installing
    # @param repeat [Boolean] whether to run the suite again and again, up to
    #   REPEATS times or REPEAT_SECONDS, and stop at the first failure
    # @yieldparam copy [String] the project after a run, before it is deleted
    def attempt(name, prepare: nil, repeat: false)
      Dir.mktmpdir("reanimate-") do |place|
        place = File.realpath(place)
        copy = File.join(place, "app")
        FileUtils.cp_r(@source, copy)
        @tree = ProjectFiles.new(copy)
        FileUtils.mkdir_p(File.join(place, "home"))
        result = run(name, place, prepare, repeat)
        yield copy if block_given?
        result
      end
    end

    private

    def run(name, place, prepare, repeat)
      {prepare: prepare, install: @ecosystem.install}.compact.each do |stage, command|
        outcome = contained(command, place, network: "bridge", seconds: INSTALL_SECONDS)
        return Attempt.new(name, stage, outcome.output) unless outcome.success?
      end
      @kept = @ecosystem.lockfiles.to_h { |file| [file, @tree.read(file)] }.compact
      repeat ? again_and_again(name, place) : judged(name, suite(place), 0)
    end

    # The suite as it would be proposed: installing runs the project's code,
    # and so does every test, and either could have changed what runs next.
    def suite(place)
      original = ProjectFiles.new(@source)
      original.all.each do |path|
        next if @kept.key?(path)

        content = original.read(path)
        @tree.write(path, content) if content && @tree.read(path) != content
      end
      contained(@test, place, network: "none", seconds: TEST_SECONDS)
    end

    # Counted here and not by the project, which can write what it likes.
    def again_and_again(name, place)
      stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + REPEAT_SECONDS
      last = nil
      REPEATS.times do |before|
        last = judged(name, suite(place), before)
        break if !last.passed? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > stop
      end
      last
    end

    # @param before [Integer] how often it had passed already
    def judged(name, outcome, before)
      attempt = Attempt.new(name, :passed, outcome.output, before + 1)
      return attempt.tap { |empty| empty.stage = :empty } if outcome.success? && attempt.tests&.zero?
      return attempt if outcome.success?

      Attempt.new(name, before.positive? ? :unsteady : :test, outcome.output, before)
    end

    def contained(command, place, network:, seconds:)
      container = "reanimate-#{SecureRandom.hex(6)}"
      argv = [@engine, "run", "--rm", "--name", container, *LIMITS, "--network", network, "--user", "#{Process.uid}:#{Process.gid}",
        "--volume", "#{place}/app:/work/app", "--volume", "#{place}/home:/work/home", "--workdir", "/work/app", *environment.flat_map { |key, value| ["--env", "#{key}=#{value}"] },
        @ecosystem.image, "sh", "-c", command]
      ended = nil
      ended = BoundedCommand.run(Shellwords.join(argv), chdir: place, timeout: seconds)
    ensure
      # Ending docker's command, by time or by Ctrl-C, does not end what it
      # started.
      BoundedCommand.run(Shellwords.join([@engine, "rm", "--force", container]), chdir: place, timeout: 60) if container && (ended.nil? || ended.timed_out?)
    end

    # Everything a tool writes goes beside the copy, never into it.
    def environment = {"HOME" => HOME, "CI" => "true", **@ecosystem.environment(HOME)}
  end
end
