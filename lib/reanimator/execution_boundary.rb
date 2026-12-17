# frozen_string_literal: true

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
    attr_reader :egress, :confinement, :secrets, :limits

    # @param contract [EffectiveContract]
    def self.for_contract(contract)
      self.for(contract.security_posture, secrets: contract.secrets, limits: contract.limits)
    end

    # @param posture [SecurityPosture]
    # @param secrets [Secrets]
    # @param limits [ResourceLimits]
    def self.for(posture, secrets: Secrets.none, limits: ResourceLimits.default)
      egress = EgressControl.for(posture)
      confinement = Confinement.for(posture, secrets: secrets, net: egress.denied?)
      new(egress: egress, confinement: confinement, secrets: secrets, limits: limits)
    end

    def initialize(egress:, confinement:, secrets: Secrets.none, limits: ResourceLimits.default)
      @egress = egress
      @confinement = confinement
      @secrets = secrets
      @limits = limits
    end

    # Whether the host cannot hold a check to what the posture requires, so
    # nothing may run.
    def refused? = egress.refused? || confinement.refused?

    # Why nothing ran: each requirement that could not be met.
    def refusal = [egress, confinement].select(&:refused?).map(&:reason).join("; and ")

    # What held for the checks that ran, as the report's Mode line states it.
    def summary
      "#{egress.reason}; #{confinement.reason}; #{limits.describe(confined: confinement.confined?)}"
    end

    # Runs one command inside the boundary.
    # @return [BoundedCommand::Result]
    def run(command, workspace:, timeout:)
      env = CheckEnvironment.for(drop: secrets.env)
      BoundedCommand.run(command, chdir: workspace, timeout: timeout, env: env,
        prefix: prefix(workspace, env), rlimits: limits.spawn_options)
    end

    # Why a check that did not succeed proves nothing either way - the
    # confinement could not be set up, or the check met a resource limit -
    # or nil when its failure is the code's own.
    # @param outcome [BoundedCommand::Result]
    def unproven(outcome)
      return if outcome.success? || outcome.timed_out?
      return setup_failure(outcome) if confinement.confined? && setup_failed?(outcome)

      limit = limits.met_by(outcome)
      limits.explain(limit) if limit
    end

    private

    # One prefix does both jobs when confined: the confinement backend adds
    # the network namespace itself when egress is denied.
    def prefix(workspace, env)
      return egress.prefix unless confinement.confined?

      confinement.backend.prefix(workspace: workspace, env: env, secrets: secrets, limits: limits, net: egress.denied?)
    end

    def setup_failed?(outcome)
      (outcome.exit_code == Confinement::Linux::SETUP_FAILED && outcome.output.include?(Confinement::Linux::MARK)) ||
        outcome.output.start_with?("unshare: ")
    end

    def setup_failure(outcome)
      said = outcome.output[/#{Confinement::Linux::MARK} (.+)$/o, 1] || outcome.output.lines.first.to_s.strip
      "The check never started: its confinement could not be set up (#{said}), so nothing is known about the code."
    end
  end
end
