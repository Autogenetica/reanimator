# frozen_string_literal: true

require "securerandom"

module Reanimator
  # Everything that holds an executed check in (specification section 12):
  # the network rule ({EgressControl}), confinement to the workspace
  # ({Confinement}), the environment allowlist ({CheckEnvironment}) and the
  # resource limits ({ResourceLimits}). Every execution path - a baseline's
  # command checks, a family gate - runs commands through one of these, so
  # no path can run a check with less than the posture promises.
  #
  # Decided only when execution is requested: deciding probes the host, and
  # a read-only baseline promises never to spawn a process.
  class ExecutionBoundary
    attr_reader :egress, :confinement, :secrets, :limits, :unconfined

    # @param contract [EffectiveContract]
    def self.for_contract(contract)
      self.for(contract.security_posture, secrets: contract.secrets, limits: contract.limits,
        ruby: RubyFloor.of(contract.discovery))
    end

    # Where the host has no network namespace for a posture that denies
    # egress, a confinement backend that denies the network itself (Apple
    # `container`'s `--network none`, a backend with a `network_denial`) is
    # asked for with the network denied; once proven, that is the denial.
    # A backend without one (Linux) is asked exactly as before.
    # @param posture [SecurityPosture]
    # @param secrets [Secrets]
    # @param limits [ResourceLimits]
    # @param ruby [String, nil] the contract's Ruby floor, major.minor
    def self.for(posture, secrets: Secrets.none, limits: ResourceLimits.default, ruby: nil)
      egress = EgressControl.for(posture)
      if egress.refused?
        denying = Confinement.for(posture, secrets: secrets, net: true, ruby: ruby)
        if denying.confined? && denying.backend.respond_to?(:network_denial)
          return new(egress: EgressControl.denied_by(denying.backend), confinement: denying, secrets: secrets, limits: limits)
        end
      end
      confinement = Confinement.for(posture, secrets: secrets, net: egress.denied?, ruby: ruby)
      new(egress: egress, confinement: confinement, secrets: secrets, limits: limits)
    end

    def initialize(egress:, confinement:, secrets: Secrets.none, limits: ResourceLimits.default)
      @egress = egress
      @confinement = confinement
      @secrets = secrets
      @limits = limits
      @unconfined = []
    end

    # Whether the host cannot hold a check to what the posture requires, so
    # nothing may run.
    def refused? = egress.refused? || confinement.refused?

    # Why nothing ran: each requirement that could not be met.
    def refusal = [egress, confinement].select(&:refused?).map(&:reason).join("; and ")

    # What held for the checks that ran, as the report's Mode line states it.
    def summary
      [egress.reason, confinement.reason, limits_held, *unconfined_note].join("; ")
    end

    # Runs one command inside the boundary.
    # @return [BoundedCommand::Result]
    def run(command, workspace:, timeout:)
      env = CheckEnvironment.for(drop: secrets.env)
      return within(command, workspace, timeout, env) unless confinement.confined? && (why = unsupported(command, workspace))
      return not_run(why) if confinement.required || egress.denied?

      # Best effort: this check cannot be held here, so it runs as an
      # unconfined check would, and the Mode line says so.
      unconfined << command
      BoundedCommand.run(command, chdir: workspace, timeout: timeout, env: env, prefix: egress.prefix || [],
        rlimits: limits.spawn_options)
    end

    # Why a check that did not succeed proves nothing either way - it was
    # not run, the confinement could not be set up, it met a resource limit
    # or the confinement lacked what it needs - or nil when its failure is
    # the code's own.
    # @param outcome [BoundedCommand::Result]
    def unproven(outcome)
      return outcome.refused if outcome.refused
      return if outcome.success? || outcome.timed_out?
      return setup_failure(outcome) if outcome.started == false

      limit = limits.met_by(outcome)
      return limits.explain(limit, scope: scope) if limit

      backend = confinement.backend
      backend.unmet(outcome) if outcome.started && backend.respond_to?(:unmet)
    end

    private

    def within(command, workspace, timeout, env)
      nonce = SecureRandom.hex(16)
      plan = launch(workspace, nonce, env)
      ended = true
      outcome = begin
        BoundedCommand.run(command, chdir: workspace, timeout: timeout, env: plan.env, prefix: plan.prefix,
          rlimits: plan.rlimits || limits.spawn_options)
      ensure
        ended = plan.teardown.call if plan.teardown
      end
      outcome = confinement.confined? ? started(outcome, nonce) : outcome
      ended ? outcome : survived(outcome)
    end

    # What runs a check, and what ends it. One prefix does both jobs when
    # confined: the confinement backend denies the network itself when
    # egress is denied. The confinement is planned from Reanimator's own
    # environment (`host:`), never the check's, which the contract may thin
    # out.
    def launch(workspace, nonce, env)
      return Launch.new(prefix: egress.prefix, env: env) unless confinement.confined?

      backend = confinement.backend
      plan = {workspace: workspace, host: CheckEnvironment.base, secrets: secrets, limits: limits,
              net: egress.denied?, nonce: nonce}
      return backend.launch(env: env, **plan) if backend.respond_to?(:launch)

      Launch.new(prefix: backend.prefix(**plan), env: env)
    end

    # What runs a check: the argv in front of `sh -c`, the environment and
    # rlimits that start with, and what must run once it ends (nil for
    # nothing); rlimits nil means the limits' own ({ResourceLimits#spawn_options}).
    Launch = Struct.new(:prefix, :env, :teardown, :rlimits)

    def unsupported(command, workspace)
      backend = confinement.backend
      return unless backend.respond_to?(:unsupported)

      backend.unsupported(command, workspace: workspace, secrets: secrets, host: CheckEnvironment.base)
    end

    def not_run(why)
      needs = confinement.required || "posture's denied network"
      BoundedCommand::Result.new(success: false, output: "", duration: 0, timed_out: false,
        refused: "Not run: the #{needs} requires checks confined to their workspace, and this one cannot be " \
          "confined here: #{why}.")
    end

    # A check whose container outlived it proves nothing, whatever it
    # printed: what it left running could change its workspace after.
    def survived(outcome)
      outcome.success = false
      outcome.refused = "The check's container could not be removed after it ended, so something it started may " \
        "still be running; nothing is known about the code."
      outcome
    end

    def limits_held
      backend = confinement.backend
      return backend.describe_limits(limits) if confinement.confined? && backend.respond_to?(:describe_limits)

      limits.describe(confined: confinement.confined?)
    end

    def scope
      backend = confinement.backend
      (confinement.confined? && backend.respond_to?(:limit_scope)) ? backend.limit_scope : {}
    end

    def unconfined_note
      return [] if unconfined.empty?

      ["#{Printable.text(unconfined.uniq.join(", "))} could not be confined here and ran unconfined: #{Confinement.exposure}"]
    end

    # Whether the confinement said the check started - a line carrying a
    # nonce that only the setup knows until it has printed the line, before
    # the check runs - and the output without that first copy of it.
    def started(outcome, nonce)
      line = "#{Confinement.started_line(nonce)}\n"
      outcome.started = outcome.output.include?(line)
      outcome.output = outcome.output.sub(line, "")
      outcome.nonce = nonce
      outcome
    end

    def setup_failure(outcome)
      said = outcome.output[/reanimator-confinement\[#{outcome.nonce}\]: (.+)$/, 1] || outcome.output.lines.first.to_s.strip
      "The check never started: its confinement could not be set up (#{said}), so nothing is known " \
        "about the code."
    end
  end
end
