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
  # - `balanced` and `custom` take it where the host can prove it, and
  #   otherwise run unconfined and say so.
  # - A contract that declares secrets - paths to hide or environment names
  #   to drop - requires it under any posture ({Secrets#require_confinement?}):
  #   a declared secret that silently stayed readable is the
  #   promise-without-a-keeper this codebase refuses.
  module Confinement
    # How one run's checks are confined.
    #
    # mode    - :confined, :unconfined or :refused
    # backend - the proven backend (nil unless confined)
    # reason  - plain-language statement of what holds, or why it does not
    Decision = Struct.new(:mode, :backend, :reason) do
      def confined? = mode == :confined

      def refused? = mode == :refused
    end

    # The outcome of probing a backend: the backend, proven, or why not.
    Proof = Struct.new(:backend, :failure)

    REQUIRED_POSTURES = %i[strict local].freeze

    # Backends tried in order. macOS (Apple `container`, ADR-010 decision 2)
    # is a later slice and slots in here.
    BACKENDS = -> { [Linux] }

    module_function

    # @param posture [SecurityPosture]
    # @param secrets [Secrets]
    # @param net [Boolean] whether the run also denies network egress
    # @param proof [#call] (net) -> Proof
    # @return [Decision]
    def for(posture, secrets: Secrets.none, net: false, proof: method(:proof))
      found = proof.call(net)
      return Decision.new(mode: :confined, backend: found.backend, reason: found.backend.description) if found.backend

      if required?(posture, secrets)
        Decision.new(mode: :refused, reason: "the #{requirement(posture, secrets)} requires checks confined to their " \
          "workspace and this runner cannot prove it (#{found.failure})")
      else
        Decision.new(mode: :unconfined, reason: "not confined (#{found.failure}): #{exposure}")
      end
    end

    # What an unconfined check could reach, as the report states it.
    def exposure
      if Process.uid.zero?
        "checks ran as root with full capabilities, able to read and change anything on this host, " \
          "Reanimator's own environment included"
      else
        "checks ran as you, able to read your home directory and Reanimator's own environment, write outside " \
          "their copy, signal your processes, and leave running a process that left their session or outlived a Reanimator killed outright"
      end
    end

    # The line a confinement backend prints once its setup is done and just
    # before the check starts. The nonce is made per run and kept from the
    # check: the Linux backend hands the line to the waiting shell on a
    # descriptor it closes before the check runs, so it is in no argv or
    # environment the check's /proc shows. A check cannot print the line
    # itself, and a run without it is one whose check never started.
    def started_line(nonce) = "reanimator-confinement[#{nonce}]: started"

    def required?(posture, secrets) = REQUIRED_POSTURES.include?(posture.to_sym) || secrets.require_confinement?

    def requirement(posture, secrets)
      return "#{posture} posture" if REQUIRED_POSTURES.include?(posture.to_sym)

      "contract's secrets (security.secrets)"
    end

    # The first backend proven on this host, or why none was. Probed once per
    # process and network setting: what the kernel allows does not change
    # while running.
    # @return [Proof]
    def proof(net = false)
      @proofs ||= {}
      return @proofs[net] if @proofs.key?(net)

      @proofs[net] = probe(net)
    end

    def probe(net)
      failures = BACKENDS.call.map do |backend|
        failure = backend.unproven(net: net)
        return Proof.new(backend: backend) unless failure

        failure
      end
      Proof.new(failure: failures.join("; "))
    end
  end
end
