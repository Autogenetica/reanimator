# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "tmpdir"

module Reanimator
  # A Docker volume that holds one project, and the containers that work on
  # it: each runs one command, with limits and nothing else of this machine,
  # and is gone after it. What the commands mean is the {Workbench}'s.
  class ProjectContainers
    LIMITS = %w[--log-driver none --memory 4g --memory-swap 4g --cpus 4 --pids-limit 1024 --cap-drop ALL --security-opt no-new-privileges].freeze
    # Docker's client fills these from the user's own settings, passwords
    # included.
    PROXIES = %w[http_proxy https_proxy ftp_proxy no_proxy all_proxy].flat_map { |name| [name, name.upcase] }.freeze
    APP = "/tmp/app"
    HOME = "/tmp/home"
    PULL_SECONDS = 1800
    COPY_SECONDS = 300
    OUTPUT = 1 << 20

    # Docker itself did not do what was asked, so nothing was found out.
    class Unavailable < Error; end
    DOCKER_FAILED = 125
    SETUP_FAILED = 97
    KILLED = 137

    # Said on standard error just before the command, whose own goes to its
    # output: without it the command never ran, whatever number came back.
    STARTED = "reanimate: started"

    # Docker mounts an empty directory for one that its machine cannot see.
    SEEN = "test \"$(find /draft -mindepth 1 -maxdepth 1 -printf x | wc -c)\" -eq %d || { echo 'Docker cannot see the temporary directory of this machine (TMPDIR)' >&2; false; }"
    COPY = "mkdir #{APP} #{HOME} && cp -a /draft/. #{APP}/"
    # A link in the place of either could lead a later step elsewhere.
    REAL = "for d in %1$s/app %1$s/home; do { test -d $d && ! test -L $d; } || { echo \"installing replaced $d\" >&2; false; } || exit #{SETUP_FAILED}; done"
    # `tar` takes away what is at a path and makes it anew, links and modes
    # included, and follows none that installing put there. What it cannot lay
    # down ends the run. The directory is entered once, before that.
    FRESH = "#{COPY.sub("cp -a /draft/. #{APP}/", "cp -a /snap/app/. #{APP}/ && cp -a /snap/home/. #{HOME}/")} && cd #{APP} && { tar -C /draft -cf - . || touch /tmp/unread; } | tar -xpf - && ! test -e /tmp/unread"

    # The user's Docker, never one that a repository could supply through PATH.
    # @return [String, nil]
    def self.engine = Git.trusted_path(Dir.pwd).map { |dir| File.join(dir, "docker") }.find { |path| File.file?(path) && File.executable?(path) }

    # Cleaning up is not interrupted: a signal that comes then waits for it.
    # @yieldparam containers [ProjectContainers] until the block ends
    def self.open(engine, ecosystem)
      HeldSignals.during do |signals|
        place = Dir.mktmpdir("reanimate-")
        containers = new(engine, ecosystem, File.join(File.realpath(place), "passwd"))
        containers.start
        yield containers
      ensure
        signals.hold
        containers&.remove
        FileUtils.remove_entry(place) if place
      end
    end

    # @param ecosystem [Ecosystem] for its image, and where its tools keep things
    # @param accounts [String] where to write who the user is in there
    def initialize(engine, ecosystem, accounts)
      @engine = engine
      @ecosystem = ecosystem
      @accounts = accounts
      @volume = "reanimate-#{SecureRandom.hex(8)}"
    end

    def start
      # Some programs ask who runs them, and fail where the number has no name.
      File.write(@accounts, "#{"reanimate:x:#{Process.uid}:#{Process.gid}::#{HOME}:/bin/sh\n" unless Process.uid.zero?}root:x:0:0:root:/root:/bin/sh\n")
      have_image
      @made = true
      docker("volume", "create", @volume)
    end

    # A container that was still being made when its client was stopped can
    # hold the volume.
    def remove
      return unless @made

      Tool.run(@engine, "ps", "--all", "--quiet", "--filter", "name=#{@volume}", seconds: 60).out.split.each { |container| end_container(container) }
      discard(@volume, "volume", "rm", "--force")
    end

    # Puts a project into the volume.
    def fill(source)
      copied = run(:copy, COPY, draft: source, seconds: COPY_SECONDS)
      raise Unavailable, "The project could not be copied into a container, so nothing was found out: #{last_line(copied.out)}" unless copied.success?
    end

    # A plain file of the project as it is in the volume.
    # @return [String, nil] nil for anything else, or what is over the limit
    def read(file, limit:)
      script = "test -f \"$0\" && ! test -L \"$0\" && head -c #{limit + 1} \"$0\""
      outcome = run(:lockfile, script, file, seconds: 60, limit: limit * 2, quiet: true)
      outcome.out if outcome.success? && outcome.out.bytesize <= limit
    end

    # @param files [Array<String>] of the project at `draft`
    # @return [String, nil] the first that is not the same in the volume
    def replaced(draft, files)
      return if files.empty?

      script = 'for f; do if [ -e "/draft/$f" ]; then [ -f "./$f" ] && ! [ -L "./$f" ] && cmp -s "/draft/$f" "./$f"; else ! [ -e "./$f" ]; fi || { printf %s "$f"; exit 3; }; done'
      outcome = run(:compare, script, "sh", *files, draft: draft, seconds: 60)
      return if outcome.success?

      (outcome.code == 3) ? Printable.line(outcome.out) : raise(Unavailable, "What installing left could not be compared, so nothing was found out: #{last_line(outcome.out)}")
    end

    # One command in a container of its own.
    # @param stage [Symbol] :test gets a fresh copy of the volume and what is
    #   proposed over it; the others work on the volume
    # @param draft [String, nil] a directory it can read
    # @return [Tool::Result]
    def run(stage, command, *arguments, seconds:, draft: nil, network: "none", limit: OUTPUT, quiet: false)
      container = "#{@volume}-#{SecureRandom.hex(3)}"
      argv = ["run", "--rm", "--name", container, *LIMITS, "--network", network, "--user", "#{Process.uid}:#{Process.gid}", "--label", "reanimate.stage=#{stage}",
        "--volume", "#{@volume}:#{(stage == :test) ? "/snap:ro" : "/tmp"}", *(["--volume", "#{draft}:/draft:ro"] if draft), "--volume", "#{@accounts}:/etc/passwd:ro",
        *environment.flat_map { |key, value| ["--env", "#{key}=#{value}"] }, @ecosystem.image, "sh", "-c", wrapped(stage, seconds, quiet, (Dir.children(draft).size if draft)), command, *arguments]
      began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      outcome = Tool.run(@engine, *argv, seconds: seconds + 60, limit: limit)
      why = not_found_out(outcome, Process.clock_gettime(Process::CLOCK_MONOTONIC) - began < seconds)
      raise Unavailable, why if why

      ended = !outcome.timed_out
      outcome
    ensure
      # Ending docker's command, by time or by Ctrl-C, or losing Docker, does
      # not end what it started.
      end_container(container) if container && !ended
    end

    private

    def have_image
      docker("version")
      docker("pull", "--quiet", @ecosystem.image, seconds: PULL_SECONDS) unless Tool.run(@engine, "image", "inspect", @ecosystem.image, seconds: 60).success?
    end

    # @param early [Boolean] whether it ended before its time was up
    # @return [String, nil] why this says nothing of the project, if so
    def not_found_out(outcome, early)
      return if outcome.timed_out

      lines = outcome.err.lines.map(&:strip).reject(&:empty?)
      started = lines.include?(STARTED)
      said = lines - [STARTED]
      return "Docker's own command was ended, so nothing was found out." if outcome.code.nil? && started
      return "It was stopped from outside, or needed more memory than it may have, so nothing was found out." if started && outcome.code == KILLED && early
      return if started && !(outcome.code == DOCKER_FAILED && said.any?)
      return "The project's files could not be laid out as they would be proposed, so nothing was found out: #{Printable.line(said.first.to_s)}" if outcome.code == SETUP_FAILED

      "Docker could not run it, so nothing was found out: #{Printable.line(said.last || "it said nothing")}"
    end

    # The command is handed over as an argument, $0, and never pasted into
    # this. It is timed inside as well, for when nobody is left to end it.
    def wrapped(stage, seconds, quiet, entries)
      seen = format(SEEN, entries) if entries
      setup = {
        copy: seen,
        test: "#{format(REAL, "/snap")}; { #{seen}; } && #{FRESH}"
      }.fetch(stage) { "#{format(REAL, "/tmp")}; cd #{APP}" }
      setup = "#{setup} && #{@ecosystem.setup}" if @ecosystem.setup && stage != :copy
      "{ #{setup}; } || exit #{SETUP_FAILED}; echo '#{STARTED}' >&2; #{"exec 2>&1; " unless quiet}exec timeout --kill-after=10 #{seconds} sh -c \"$0\" \"$@\""
    end

    def docker(*arguments, seconds: 60)
      outcome = Tool.run(@engine, *arguments, seconds: seconds)
      raise Unavailable, "Docker did not do what was asked, so nothing was found out: #{last_line(outcome.err)}" unless outcome.success?
    end

    def last_line(text) = Printable.line(text.strip.lines.last.to_s.strip)

    def end_container(name) = discard(name, "rm", "--force")

    # What is going away already can refuse to be removed for a moment.
    def discard(name, *command)
      gone = 3.times.any? do |again|
        sleep 0.5 if again.positive?
        outcome = Tool.run(@engine, *command, name, seconds: 60)
        outcome.success? || outcome.err.match?(/no such (?:container|volume)/i)
      end
      return if gone

      Reanimator.logger.warn("Docker would not remove #{name}. To do it: docker #{command.join(" ")} #{name}")
    end

    # Everything a tool writes goes beside the copy, never into it.
    def environment = {"HOME" => HOME, "CI" => "true", **@ecosystem.environment(HOME), **PROXIES.to_h { |name| [name, ""] }}
  end
end
