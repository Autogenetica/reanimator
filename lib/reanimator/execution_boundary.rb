# frozen_string_literal: true

require "securerandom"
require "tmpdir"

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

    # Runs one command inside the boundary. A variable that names a place in
    # the checkout names the copy's to the check ({Relocation}).
    # @param workspace [String] the disposable copy the command runs in
    # @param origin [String] the checkout it was copied from, whose Bundler
    #   config files the copy's were filtered from and the confinement
    #   filters too ({Confinement::Linux.bundler_configs})
    # @return [BoundedCommand::Result]
    def run(command, workspace:, origin:, timeout:)
      origin = File.expand_path(origin)
      nonce = SecureRandom.hex(16)
      outcome = Dir.mktmpdir("reanimator-filtered") do |filtered|
        BoundedCommand.run(command, chdir: workspace, timeout: timeout, env: environment(workspace, origin),
          prefix: prefix(workspace, origin, nonce, filtered), rlimits: limits.spawn_options)
      end
      confinement.confined? ? started(outcome, nonce) : outcome
    end

    # Why a check that did not succeed proves nothing either way - the
    # confinement could not be set up, or the check met a resource limit -
    # or nil when its failure is the code's own.
    # @param outcome [BoundedCommand::Result]
    def unproven(outcome)
      return if outcome.success? || outcome.timed_out?
      return setup_failure(outcome) if confinement.confined? && !outcome.started

      limit = limits.met_by(outcome)
      limits.explain(limit) if limit
    end

    private

    def environment(workspace, origin)
      moved = Relocation.new(from: origin, to: workspace).environment(CheckEnvironment.base)
      CheckEnvironment.for(moved, drop: secrets.env)
    end

    # One prefix does both jobs when confined: the confinement backend adds
    # the network namespace itself when egress is denied.
    # The confinement is planned from Reanimator's own environment
    # (`host:`), never the check's, which the contract may thin out.
    # Filtered copies of credential files are written to `filtered`, which
    # outlives the check and no longer.
    def prefix(workspace, origin, nonce, filtered)
      return egress.prefix unless confinement.confined?

      confinement.backend.prefix(workspace: workspace, host: CheckEnvironment.base, secrets: secrets, limits: limits,
        net: egress.denied?, nonce: nonce, origin: origin, filtered_dir: filtered)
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
