# frozen_string_literal: true

require "fileutils"
require "securerandom"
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
    LIMITS = %w[--log-driver none --memory 4g --memory-swap 4g --cpus 4 --pids-limit 1024 --cap-drop ALL --security-opt no-new-privileges].freeze
    # Docker's client fills these from the user's own settings, passwords
    # included.
    PROXIES = %w[http_proxy https_proxy ftp_proxy no_proxy all_proxy].flat_map { |name| [name, name.upcase] }.freeze
    APP = "/tmp/app"
    HOME = "/tmp/home"
    PULL_SECONDS = 1800
    COPY_SECONDS = 300
    INSTALL_SECONDS = 900
    TEST_SECONDS = 900
    OUTPUT = 1 << 20

    # Docker itself did not do what was asked, so nothing was found out.
    class Unavailable < Error; end
    DOCKER_FAILED = 125
    SETUP_FAILED = 97

    # What each stage does before its command. Here `tar` takes away what is at
    # a path and makes it anew, links and modes included, and follows none that
    # installing put there. What it cannot lay down ends the run.
    FRESH = "cp -a /snap/app /snap/home /tmp/ && { tar -C /draft -cf - . || touch /tmp/unread; } | tar -C #{APP} -xpf - && ! test -e /tmp/unread && "
    COPY = "mkdir #{APP} #{HOME} && cp -a /draft/. #{APP}/"

    # How each runner says how many tests it ran; the first that speaks.
    COUNTS = [/\btest result: \w+\. (\d+) passed; \d+ failed/, /^(\d+) examples?, /, /^(\d+) (?:runs|tests), /, /^Tests: .*?(\d+) total/, /^(?:#|ℹ) tests (\d+)$/].freeze

    # One attempt: how far it came, and what was printed where it stopped.
    # runs - how often the suite passed, one after another.
    # lockfiles - the project's, by name, as installing left them.
    Attempt = Struct.new(:name, :stage, :output, :runs, :lockfiles) do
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
      raise Unavailable, "Running a project's tests needs Docker, or something with its command line, and none was found." unless engine

      @source = source
      @ecosystem = ecosystem
      @test = test
      @engine = engine
    end

    def self.engine = Git.trusted_path(Dir.pwd).map { |dir| File.join(dir, "docker") }.find { |path| File.file?(path) && File.executable?(path) }

    # @param prepare [String, nil] what to do to the copy before installing
    # @param repeat [Boolean] whether to run the suite again and again, up to
    #   REPEATS times or REPEAT_SECONDS, and stop at the first failure. The
    #   lockfiles then have to be what they would be proposed as.
    # @return [Attempt]
    def attempt(name, prepare: nil, repeat: false)
      have_image
      volume = "reanimate-#{SecureRandom.hex(8)}"
      docker("volume", "create", volume)
      copied = contained(:copy, COPY, volume: volume, draft: @source, seconds: COPY_SECONDS)
      raise Unavailable, "The project could not be copied into a container, so nothing was found out: #{last_line(copied.out)}" unless copied.success?

      # Building ahead is only for speed: what it makes is not made again for
      # every run.
      {prepare: prepare, install: @ecosystem.install, test: (@ecosystem.build if repeat)}.compact.each do |stage, command|
        outcome = contained((stage == :test) ? :build : stage, command, volume: volume, network: (stage == :test) ? "none" : "bridge", seconds: INSTALL_SECONDS)
        return Attempt.new(name, stage, outcome.out, 0) unless outcome.success?
      end
      locked = lockfiles(volume)
      return Attempt.new(name, :moved, "", 0, locked) if repeat && moved?(locked)

      as_proposed(locked) { |draft| judge(name, volume, draft, repeat, locked) }
    ensure
      remove(volume) if volume
    end

    private

    def have_image
      docker("version")
      docker("pull", "--quiet", @ecosystem.image, seconds: PULL_SECONDS) unless Tool.run(@engine, "image", "inspect", @ecosystem.image, seconds: 60).success?
    end

    # As installing left them. One that is no plain file any more, or too
    # large, is not among them.
    def lockfiles(volume)
      kept = ProjectFiles.new(@source)
      @ecosystem.lockfiles.select { |file| kept.file?(file) }.to_h do |file|
        script = "test -f \"$0\" && ! test -L \"$0\" && head -c #{ProjectFiles::LIMIT + 1} \"$0\""
        outcome = contained(:lockfile, script, file, volume: volume, seconds: 60, limit: ProjectFiles::LIMIT * 2, quiet: true)
        [file, (outcome.out if outcome.success? && outcome.out.bytesize <= ProjectFiles::LIMIT)]
      end.compact
    end

    def moved?(locked)
      kept = ProjectFiles.new(@source)
      @ecosystem.lockfiles.any? { |file| kept.file?(file) && kept.text(file) != locked[file] }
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
    def judge(name, volume, draft, repeat, locked)
      stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + REPEAT_SECONDS
      last = nil
      (repeat ? REPEATS : 1).times do |before|
        last = judged(name, contained(:test, @test, volume: volume, draft: draft, seconds: TEST_SECONDS), before, locked)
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

    # One command in a container of its own.
    # @param stage [Symbol] :test gets a fresh copy of the volume and what is
    #   proposed over it; the others work on the volume
    def contained(stage, command, *arguments, volume:, seconds:, draft: nil, network: "none", limit: OUTPUT, quiet: false)
      container = "#{volume}-#{SecureRandom.hex(3)}"
      argv = ["run", "--rm", "--name", container, *LIMITS, "--network", network, "--user", "#{Process.uid}:#{Process.gid}", "--label", "reanimate.stage=#{stage}",
        "--volume", "#{volume}:#{(stage == :test) ? "/snap:ro" : "/tmp"}", *(["--volume", "#{draft}:/draft:ro"] if draft),
        *environment.flat_map { |key, value| ["--env", "#{key}=#{value}"] }, @ecosystem.image, "sh", "-c", wrapped(stage, seconds, quiet), command, *arguments]
      outcome = Tool.run(@engine, *argv, seconds: seconds + 60, limit: limit)
      raise Unavailable, unavailable(outcome) if not_run?(outcome)

      outcome
    ensure
      # Ending docker's command, by time or by Ctrl-C, does not end what it
      # started.
      end_container(container) if container && (outcome.nil? || outcome.timed_out)
    end

    # Whether the command never ran. It could end with the same number itself,
    # but the command's own errors go to its output, so that what is said
    # beside that comes from Docker, or from before the command.
    def not_run?(outcome) = [DOCKER_FAILED, SETUP_FAILED].include?(outcome.code) && !outcome.err.strip.empty?

    def unavailable(outcome)
      return "Docker could not run it, so nothing was found out: #{last_line(outcome.err)}" if outcome.code == DOCKER_FAILED

      "After installing, the project's files could not be put back as they were, so nothing was found out: #{Printable.line(outcome.err.strip.lines.first.strip)}"
    end

    # The command is handed over as an argument, $0, and never pasted into
    # this. It is timed inside as well, for when nobody is left to end it.
    def wrapped(stage, seconds, quiet)
      setup = "{ #{FRESH if stage == :test}cd #{APP}; } || exit #{SETUP_FAILED}; " unless stage == :copy
      "#{setup}#{"exec 2>&1; " unless quiet}exec timeout --kill-after=10 #{seconds} sh -c \"$0\" \"$@\""
    end

    def docker(*arguments, seconds: 60)
      outcome = Tool.run(@engine, *arguments, seconds: seconds)
      raise Unavailable, "Docker did not do what was asked, so nothing was found out: #{last_line(outcome.err)}" unless outcome.success?
    end

    def last_line(text) = Printable.line(text.strip.lines.last.to_s.strip)

    def end_container(name) = discard(name, "rm", "--force")

    # A container that was still being made when its client was stopped can
    # hold the volume.
    def remove(volume)
      Tool.run(@engine, "ps", "--all", "--quiet", "--filter", "name=#{volume}", seconds: 60).out.split.each { |container| end_container(container) }
      discard(volume, "volume", "rm", "--force")
    end

    def discard(name, *command)
      return if Tool.run(@engine, *command, name, seconds: 60).success?

      Reanimator.logger.warn("Docker would not remove #{name}. To do it: docker #{command.join(" ")} #{name}")
    end

    # Everything a tool writes goes beside the copy, never into it.
    def environment = {"HOME" => HOME, "CI" => "true", **@ecosystem.environment(HOME), **PROXIES.to_h { |name| [name, ""] }}
  end
end
