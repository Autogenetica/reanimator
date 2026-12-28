# frozen_string_literal: true

module Reanimator
  # Decides whether executed checks are confined to their disposable workspace
  # (specification section 12, ADR-010): a read-only system, the workspace the
  # only place a write lands, $HOME and declared secrets hidden, a private
  # /tmp, and no process outliving its check.
  #
  # Built as {EgressControl} is: a backend is probed once per process and
  # trusted only after the probe has proven each property; where confinement
  # is required and unproven, execution is *refused*, never silently run
  # without it.
  #
  # - `strict` and `local` require it (ADR-010 decision 1).
  # - `balanced` and `custom` take it where the host can prove it. Where it
  #   cannot, they refuse as well, unless the user allowed an unconfined run
  #   (`--allow-unconfined`), which then says so. Only the user can: a
  #   repository's contract cannot, and no environment variable does, since
  #   a repository's .envrc may set one.
  # - A contract that declares secrets - paths to hide or environment names
  #   to drop - requires it under any posture ({Secrets#require_confinement?}):
  #   a declared secret that silently stayed readable is the
  #   promise-without-a-keeper this codebase refuses.
  module Confinement
    # How one run's checks are confined.
    #
    # mode     - :confined, :unconfined or :refused
    # backend  - the proven backend (nil unless confined)
    # reason   - plain-language statement of what holds, or why it does not
    # required - what requires it ("strict posture", the contract's
    #            secrets), or nil where it is best effort; a check the
    #            backend cannot hold is then not run without it
    Decision = Struct.new(:mode, :backend, :reason, :required) do
      def confined? = mode == :confined

      def refused? = mode == :refused
    end

    # The outcome of probing a backend: the backend, proven, or why not.
    Proof = Struct.new(:backend, :failure)

    REQUIRED_POSTURES = %i[strict local].freeze

    # Backends tried in order, given the contract's Ruby floor (Apple
    # `container` picks its toolchain image by it, ADR-010 decision 6). Only
    # those for this platform are probed (see {.probe}).
    BACKENDS = ->(ruby = nil) { [Linux, AppleContainer.for(ruby)] }

    module_function

    # @param posture [SecurityPosture]
    # @param secrets [Secrets]
    # @param net [Boolean] whether the run also denies network egress
    # @param ruby [String, nil] the contract's Ruby floor, major.minor
    # @param allow_unconfined [Boolean] whether the user allowed checks to run
    #   unconfined where nothing requires confinement
    # @param proof [#call, nil] (net) -> Proof; by default {.proof}
    # @return [Decision]
    def for(posture, secrets: Secrets.none, net: false, ruby: nil, allow_unconfined: false, proof: nil)
      found = (proof || ->(asked) { self.proof(asked, ruby) }).call(net)
      required = requirement(posture, secrets) if required?(posture, secrets)
      if found.backend
        return Decision.new(mode: :confined, backend: found.backend, reason: found.backend.description, required: required)
      end

      if required
        Decision.new(mode: :refused, required: required, reason: "the #{required} requires checks confined to their " \
          "workspace and this runner cannot prove it (#{found.failure})#{remedy(found.failure)}#{"; --allow-unconfined does not change that" if allow_unconfined}")
      elsif !allow_unconfined
        Decision.new(mode: :refused, reason: "this runner cannot prove that checks are confined to their workspace " \
          "(#{found.failure})#{remedy(found.failure)}; reanimator --allow-unconfined COMMAND runs them anyway: checks then run #{reach}")
      else
        Decision.new(mode: :unconfined, reason: "not confined (#{found.failure}): #{exposure}")
      end
    end

    # What an unconfined check could reach, as the report states it.
    def exposure
      "checks ran #{reach}"
    end

    # The same for one that is yet to run.
    def reach
      if Process.uid.zero?
        "as root with full capabilities, able to read and change anything on this host, " \
          "Reanimator's own environment included"
      else
        "as you, able to read your home directory and Reanimator's own environment, write outside " \
          "their copy, signal your processes, and leave running a process that left their session or outlived a Reanimator killed outright"
      end
    end

    # What lets Docker's containers make the namespaces and mount their /proc.
    CONTAINER_OPTIONS = "--security-opt seccomp=unconfined --security-opt apparmor=unconfined --security-opt systempaths=unconfined"

    # What would let this host confine, where the failure says: better than
    # running unconfined, so it is named first.
    def remedy(failure)
      return "; to confine them, run Reanimator as an ordinary user" if Process.uid.zero? && RUBY_PLATFORM.include?("linux") && !failure.include?("ordinary user")
      return "; to confine them in a container, start it with #{CONTAINER_OPTIONS}" if failure.include?("could not mount /proc")
      return unless failure.match?(/\bunshare: /) # its own words differ by kernel and by what restricts it

      "; to confine them, allow unprivileged user namespaces on this host (on Ubuntu: " \
        "sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0; a container has to be started with #{CONTAINER_OPTIONS})"
    end

    # The line a confinement backend prints once its setup is done and just
    # before the check starts. A run without it is one whose check never
    # started, and that is decided by the first copy of the line in the
    # output, which the setup prints before the check exists.
    #
    # So the nonce, made per run, only has to stay secret until the setup
    # has printed the line, and nothing the check does after can change
    # whether it started. A check may learn the nonce afterwards: the Linux
    # backend keeps it out of every argv and environment the check's /proc
    # shows, but where ptrace_scope is 0 a check can read the waiting
    # shell's memory. Knowing it, a check can at most print the line again,
    # which cannot fake a setup failure or change a result.
    def started_line(nonce) = "reanimator-confinement[#{nonce}]: started"

    def required?(posture, secrets) = REQUIRED_POSTURES.include?(posture.to_sym) || secrets.require_confinement?

    def requirement(posture, secrets)
      return "#{posture} posture" if REQUIRED_POSTURES.include?(posture.to_sym)

      "contract's secrets (security.secrets)"
    end

    # The first backend proven on this host, or why none was. Probed once per
    # process, network setting and Ruby floor: what the host allows does not
    # change while running.
    # @return [Proof]
    def proof(net = false, ruby = nil)
      @proofs ||= {}
      key = [net, ruby]
      return @proofs[key] if @proofs.key?(key)

      @proofs[key] = probe(net, ruby)
    end

    # Probes the backends for this platform; where none is, every backend
    # says why it does not apply.
    def probe(net, ruby = nil)
      backends = BACKENDS.call(ruby)
      local = backends.select(&:here?)
      failures = (local.empty? ? backends : local).map do |backend|
        failure = backend.unproven(net: net)
        return Proof.new(backend: backend) unless failure

        failure
      end
      Proof.new(failure: failures.join("; "))
    end
  end
end
