# frozen_string_literal: true

require "securerandom"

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

    # What each stage does before its command. Here `tar` takes away what is at
    # a path and makes it anew, links and modes included, and follows none that
    # installing put there. What it cannot lay down ends the run.
    FRESH = "cp -a /snap/app /snap/home /tmp/ && { tar -C /draft -cf - . || touch /tmp/unread; } | tar -C #{APP} -xpf - && ! test -e /tmp/unread && "
    COPY = "mkdir #{APP} #{HOME} && cp -a /draft/. #{APP}/"

    # The user's Docker, never one that a repository could supply through PATH.
    # @return [String, nil]
    def self.engine = Git.trusted_path(Dir.pwd).map { |dir| File.join(dir, "docker") }.find { |path| File.file?(path) && File.executable?(path) }

    # @yieldparam containers [ProjectContainers] until the block ends
    def self.open(engine, ecosystem)
      containers = new(engine, ecosystem)
      containers.start
      yield containers
    ensure
      containers&.remove
    end

    # @param ecosystem [Ecosystem] for its image, and where its tools keep things
    def initialize(engine, ecosystem)
      @engine = engine
      @ecosystem = ecosystem
      @volume = "reanimate-#{SecureRandom.hex(8)}"
    end

    def start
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

    # One command in a container of its own.
    # @param stage [Symbol] :test gets a fresh copy of the volume and what is
    #   proposed over it; the others work on the volume
    # @param draft [String, nil] a directory it can read
    # @return [Tool::Result]
    def run(stage, command, *arguments, seconds:, draft: nil, network: "none", limit: OUTPUT, quiet: false)
      container = "#{@volume}-#{SecureRandom.hex(3)}"
      argv = ["run", "--rm", "--name", container, *LIMITS, "--network", network, "--user", "#{Process.uid}:#{Process.gid}", "--label", "reanimate.stage=#{stage}",
        "--volume", "#{@volume}:#{(stage == :test) ? "/snap:ro" : "/tmp"}", *(["--volume", "#{draft}:/draft:ro"] if draft),
        *environment.flat_map { |key, value| ["--env", "#{key}=#{value}"] }, @ecosystem.image, "sh", "-c", wrapped(stage, seconds, quiet), command, *arguments]
      outcome = Tool.run(@engine, *argv, seconds: seconds + 60, limit: limit)
      raise Unavailable, unavailable(outcome) if not_run?(outcome)

      outcome
    ensure
      # Ending docker's command, by time or by Ctrl-C, does not end what it
      # started.
      end_container(container) if container && (outcome.nil? || outcome.timed_out)
    end

    private

    def have_image
      docker("version")
      docker("pull", "--quiet", @ecosystem.image, seconds: PULL_SECONDS) unless Tool.run(@engine, "image", "inspect", @ecosystem.image, seconds: 60).success?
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

    def discard(name, *command)
      return if Tool.run(@engine, *command, name, seconds: 60).success?

      Reanimator.logger.warn("Docker would not remove #{name}. To do it: docker #{command.join(" ")} #{name}")
    end

    # Everything a tool writes goes beside the copy, never into it.
    def environment = {"HOME" => HOME, "CI" => "true", **@ecosystem.environment(HOME), **PROXIES.to_h { |name| [name, ""] }}
  end
end
