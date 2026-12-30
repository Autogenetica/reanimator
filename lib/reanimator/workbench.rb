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

    # One attempt: how far it came, and what was printed where it stopped.
    # runs - how often the suite passed, one after another.
    Attempt = Struct.new(:name, :stage, :output, :runs) do
      def passed? = stage == :passed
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
      outcome = contained(repeat ? repeated : @test, place, network: "none", seconds: TEST_SECONDS)
      runs = repeat ? File.read(File.join(place, "home", "runs")).to_i : 1
      return Attempt.new(name, :passed, outcome.output, runs) if outcome.success?

      Attempt.new(name, (runs.positive? && repeat) ? :unsteady : :test, outcome.output, repeat ? runs : 0)
    rescue SystemCallError
      Attempt.new(name, :test, outcome&.output.to_s, 0) # it kept no count
    end

    def repeated
      <<~SH
        i=0; stop=$(($(date +%s) + #{REPEAT_SECONDS})); echo 0 > #{HOME}/runs
        while [ "$i" -lt #{REPEATS} ] && [ "$(date +%s)" -lt "$stop" ]; do
          (#{@test}
          ) > #{HOME}/last 2>&1 || { cat #{HOME}/last; exit 1; }
          i=$((i + 1)); echo "$i" > #{HOME}/runs
        done
      SH
    end

    def contained(command, place, network:, seconds:)
      container = "reanimate-#{SecureRandom.hex(6)}"
      argv = [@engine, "run", "--rm", "--name", container, *LIMITS, "--network", network, "--user", "#{Process.uid}:#{Process.gid}",
        "--volume", "#{place}:/work", "--workdir", "/work/app", *environment.flat_map { |key, value| ["--env", "#{key}=#{value}"] },
        @ecosystem.image, "sh", "-c", command]
      BoundedCommand.run(Shellwords.join(argv), chdir: place, timeout: seconds).tap do |outcome|
        # Ending docker's command does not end what it started.
        BoundedCommand.run(Shellwords.join([@engine, "kill", container]), chdir: place, timeout: 30) if outcome.timed_out?
      end
    end

    # Everything a tool writes goes beside the copy, never into it.
    def environment = {"HOME" => HOME, "CI" => "true", **@ecosystem.environment(HOME)}
  end
end
