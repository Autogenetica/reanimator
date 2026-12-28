# frozen_string_literal: true

require "fileutils"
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
    # What runs a check: the argv in front of `sh -c`, the environment and
    # rlimits that start with, and what must run once it ends (nil for
    # nothing); rlimits nil means the limits' own ({ResourceLimits#spawn_options}).
    Launch = Struct.new(:prefix, :env, :teardown, :rlimits)

    attr_reader :egress, :confinement, :secrets, :limits, :checkout, :unconfined

    # @param contract [EffectiveContract]
    # @param checkout [String, nil] the user's checkout, where the contract's
    #   own repository is a copy of it
    def self.for_contract(contract, checkout: nil)
      self.for(contract.security_posture, secrets: contract.secrets, limits: contract.limits, checkout: checkout,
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
    def self.for(posture, secrets: Secrets.none, limits: ResourceLimits.default, checkout: nil, ruby: nil)
      egress = EgressControl.for(posture)
      denying = egress.refused? && denying_confinement(posture, secrets, ruby)
      if denying
        return new(egress: EgressControl.denied_by(denying.backend), confinement: denying, secrets: secrets, limits: limits, checkout: checkout)
      end

      confinement = Confinement.for(posture, secrets: secrets, net: egress.denied?, ruby: ruby,
        allow_unconfined: Reanimator.configuration.allow_unconfined)
      # Such a backend, proven only with the network open, is refused for what
      # it could not prove with it denied.
      if egress.refused? && confinement.confined? && confinement.backend.respond_to?(:network_denial)
        confinement = Confinement.for(posture, secrets: secrets, net: true, ruby: ruby)
      end
      new(egress: egress, confinement: confinement, secrets: secrets, limits: limits, checkout: checkout)
    end

    # Confinement proven with the network denied by a backend that denies it
    # itself, or nil.
    def self.denying_confinement(posture, secrets, ruby)
      denying = Confinement.for(posture, secrets: secrets, net: true, ruby: ruby)
      denying if denying.confined? && denying.backend.respond_to?(:network_denial)
    end
    private_class_method :denying_confinement

    def initialize(egress:, confinement:, secrets: Secrets.none, limits: ResourceLimits.default, checkout: nil)
      @egress = egress
      @confinement = confinement
      @secrets = secrets
      @limits = limits
      @checkout = checkout
      @unconfined = []
      @not_run = []
      @unsettled = false
      @only_there = []
      @replayed = []
      @held = 0
      @ran = 0
    end

    # Whether the host cannot hold a check to what the posture requires, so
    # nothing may run.
    def refused? = egress.refused? || confinement.refused?

    # Why nothing ran: each requirement that could not be met.
    def refusal = [egress, confinement].select(&:refused?).map(&:reason).join("; and ")

    # What held for the checks that ran, as the report's Mode line states it.
    def summary
      [egress.reason, *held_note, *unconfined_note, *not_run_note].join("; ")
    end

    # Why nothing ran though it was asked to, with no boundary to ask.
    DISABLED = "not executed — execution is disabled (REANIMATOR_ALLOW_EXECUTION=false, or configuration.allow_execution)"

    # What a run held by this did, as a report's Mode line states it.
    def mode
      return "not executed — #{refusal}" if refused?
      return "not executed — no check could be held: #{not_run_note.join}" if all_left_out?
      return "executed — no check has a command, so none was run" if @ran.zero?

      "executed (bounded, read-only; #{summary})"
    end

    # Whether there were checks to run, and none could be held.
    def all_left_out? = @ran.zero? && @not_run.any?

    # How the checks that ran were held, in a word, for a program to read.
    # Not {#confinement}'s mode, which is what this host can do, decided
    # before any check ran: one of them may still have run outside it.
    # @return [Symbol] :confined (every check that ran), :partial, :unconfined,
    #   :refused, or :none where nothing ran
    def held
      return :refused if refused?
      return :none if @ran.zero?
      return :unconfined unless confined?
      return :confined if unconfined.empty?

      @held.zero? ? :unconfined : :partial
    end

    # Whether checks run confined, in the copy but at the checkout's path.
    def confined? = confinement.confined?

    # Which links that lead out of the checkout a check gets, or nil for
    # none; see {Isolation.copy}.
    # @return [Proc, nil]
    def links_out(origin)
      origin = File.expand_path(checkout || origin)
      ->(target) { confinement.backend.reaches?(target, origin, secrets: secrets) } if confined?
    end

    # Gives a run its disposable copies: the one its checks share, and, once a
    # check has to run unconfined after others ran in a virtual machine, one
    # for this system ({#here}). Both are gone after the block, unless
    # something may still be writing to the first.
    # @param root [String] what is copied: the checkout, or a repair's copy
    # @param links_of [String, nil] see {Isolation.copy}
    def in_copies(root, links_of: nil)
      @source = root
      @links_of = links_of
      Isolation.copy(root, secrets: secrets, links_out: links_out(root), links_of: links_of, keep: -> { unsettled? }) { |workspace| yield workspace }
    ensure
      FileUtils.remove_entry(@here, true) if @here
      @here = @source = nil
      @only_there.clear
    end

    # Why nothing more runs in a copy: a check's container could not be
    # removed, and may still be writing there.
    UNSETTLED = "an earlier check's virtual machine could not be removed and may still be writing to the same copy " \
      "(see `container ls -a`)"

    # Whether something a check started may still be writing to its copy,
    # which then must not be removed under it.
    def unsettled? = @unsettled

    # A CI matrix that picks a Gemfile by this variable would test the
    # default one in every job, and pass: a check is not given it, since it
    # names a file of the checkout and not of the check's copy.
    def warn_of_other_gemfile(origin)
      named = CheckEnvironment.base["BUNDLE_GEMFILE"].to_s
      return if @told_of_gemfile || named.empty? || %w[Gemfile gems.rb].any? { |file| File.identical?(named, File.join(origin, file)) }

      @told_of_gemfile = true
      Reanimator.logger.warn("BUNDLE_GEMFILE (#{named}) is not passed to checks, which use the repository's own Gemfile; " \
        "to test another, name it in the check, as in run: BUNDLE_GEMFILE=gemfiles/other.gemfile bundle exec rspec")
    end

    # Where a check that failed ran, if that was another system than this
    # one, for its report; or that a tool it lacked may be one of the user's
    # own, which confinement hides.
    # @return [String, nil]
    def elsewhere(outcome)
      return unless outcome.started
      return confinement.backend.elsewhere if hook?(:elsewhere)

      "a command was not found; a confined check does not see tools in your home directory" if outcome.exit_code == 127
    end

    # Runs one command inside the boundary.
    # @param workspace [String] the disposable copy the command runs in
    # @param origin [String] the checkout it was copied from, whose Bundler
    #   config files the copy's were filtered from and the confinement
    #   filters too ({Confinement::Linux.bundler_configs})
    # @return [BoundedCommand::Result]
    # @raise [PolicyViolation] when nothing may run; callers ask {refused?}
    def run(command, workspace:, origin:, timeout:)
      raise PolicyViolation, refusal if refused?

      origin = File.expand_path(checkout || origin)
      env = CheckEnvironment.for(drop: secrets.env)
      warn_of_other_gemfile(origin)
      return not_run(command, UNSETTLED) if unsettled?

      why = unsupported(command, workspace, origin)
      return not_run(command, why) if why && !may_run_unconfined?

      outcome = within(command, workspace, origin, timeout, env, held: confined?) unless why
      once_more = why || (may_run_unconfined? && fails_elsewhere?(outcome))
      unless once_more
        @held += 1
        @only_there << command if outcome.success? && hook?(:elsewhere)
        return outcome
      end

      # This check cannot be held here, or failed on another system than the
      # user's, and the user allowed an unconfined run: it runs as an
      # unconfined check does, and the Mode line says so.
      workspace = here(workspace) { |copy, earlier| @replayed << earlier and within(earlier, copy, origin, timeout, env, held: false) }
      unconfined << command
      within(command, workspace, origin, timeout, env, held: false)
    end

    # Why a check that did not succeed proves nothing either way - it was
    # not run, the confinement could not be set up, it met a resource limit
    # or the confinement lacked what it needs - or nil when its failure is
    # the code's own.
    # @param outcome [BoundedCommand::Result]
    def unproven(outcome)
      return outcome.refused if outcome.refused
      return if outcome.success?
      return setup_failure(outcome) if outcome.started == false
      return if outcome.timed_out?

      limit = limits.met_by(outcome)
      return limits.explain(limit, scope: scope) if limit

      lost = confinement.backend.lost(outcome) if outcome.started && hook?(:lost)
      return lost if lost

      lacking = unmet(outcome)
      lacking && "#{lacking}#{" reanimator --allow-unconfined COMMAND runs it unconfined." unless requires_confinement?}"
    end

    private

    # The copy for checks that run on this system. Never the one a virtual
    # machine wrote to: what a failed check left there could make it pass
    # here, and what is built for Linux does not run here. Checks share a copy
    # and build on each other, so those that passed only there run here first.
    # @yieldparam copy [String]
    # @yieldparam earlier [String] each such check's command
    def here(workspace)
      return workspace unless @source

      @here ||= Isolation.copy(@source, secrets: secrets, links_of: @links_of)
      yield @here, @only_there.shift until @only_there.empty?
      @here
    end

    # What a check that started and failed lacked in the confinement.
    def unmet(outcome)
      return if outcome.success? || outcome.timed_out? || outcome.refused

      confinement.backend.unmet(outcome) if outcome.started && hook?(:unmet)
    end

    # Whether a check failed, by its own exit, on another system than this
    # one. Not one that met a limit or its time there: what ran away in a
    # virtual machine is not let loose on the host.
    def fails_elsewhere?(outcome)
      return false if outcome.success? || outcome.timed_out? || outcome.refused || !outcome.started || !hook?(:elsewhere)

      !limits.met_by(outcome) && !confinement.backend.lost(outcome)
    end

    def requires_confinement? = !!confinement.required || egress.denied?

    def may_run_unconfined? = !requires_confinement? && Reanimator.configuration.allow_unconfined

    # Runs the command held by the confinement, or, when not `held`, behind
    # the egress prefix alone.
    # Filtered copies of credential files are written to a directory that
    # outlives the check and no longer.
    def within(command, workspace, origin, timeout, env, held:)
      @ran += 1
      nonce = SecureRandom.hex(16)
      outcome = Dir.mktmpdir("reanimator-filtered", Confinement::Linux.temporary_directory) do |filtered|
        launched(command, workspace, timeout, held ? launch(workspace, origin, nonce, env, filtered) : Launch.new(prefix: egress.prefix, env: env))
      end
      held ? started(outcome, nonce) : outcome
    end

    def launched(command, workspace, timeout, plan)
      ended = true
      outcome = begin
        BoundedCommand.run(command, chdir: workspace, timeout: timeout, env: plan.env, prefix: plan.prefix,
          rlimits: plan.rlimits || limits.spawn_options)
      ensure
        ended = plan.teardown.call if plan.teardown
        @unsettled ||= !ended
      end
      ended ? outcome : survived(outcome)
    end

    # What runs a check, and what ends it. One prefix does both jobs when
    # confined: the confinement backend denies the network itself when
    # egress is denied. The confinement is planned from Reanimator's own
    # environment (`host:`), never the check's, which the contract may thin
    # out.
    def launch(workspace, origin, nonce, env, filtered)
      backend = confinement.backend
      plan = {workspace: workspace, host: CheckEnvironment.base, secrets: secrets, limits: limits,
              net: egress.denied?, nonce: nonce, origin: origin}
      return backend.launch(env: env, **plan) if hook?(:launch)

      Launch.new(prefix: backend.prefix(**plan, filtered_dir: filtered), env: env)
    end

    # Whether the proven backend offers one of the optional hooks a backend
    # may have beyond `prefix` and `description`: `launch`, `unsupported`,
    # `unmet`, `describe_limits`, `limit_scope`.
    def hook?(name) = confinement.confined? && confinement.backend.respond_to?(name)

    def unsupported(command, workspace, origin)
      return unless hook?(:unsupported)

      confinement.backend.unsupported(command, workspace: workspace, origin: origin, secrets: secrets, host: CheckEnvironment.base)
    end

    def not_run(command, why)
      @not_run << command
      needs = confinement.required || ("posture's denied network" if egress.denied?)
      refused = if needs
        "Not run: the #{needs} requires checks confined to their workspace, and this one cannot be confined here: #{why}."
      else
        "Not run: this check cannot be confined here: #{why}." \
          "#{" reanimator --allow-unconfined COMMAND runs it anyway: it then runs #{Confinement.reach}." unless unsettled?}"
      end
      BoundedCommand::Result.new(success: false, output: "", duration: 0, timed_out: false, refused: refused)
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
      return confinement.backend.describe_limits(limits) if hook?(:describe_limits)

      limits.describe(confined: confinement.confined?)
    end

    def scope = hook?(:limit_scope) ? confinement.backend.limit_scope : {}

    # What held for the checks that ran confined, or for all where none ran
    # otherwise. Where some did, it says that it is not of them.
    def held_note
      return [confinement.reason, limits_held] if unconfined.empty?
      return ["no check's result is of a confined run"] if @held.zero?

      ["except for the checks named below, #{confinement.reason}", limits_held]
    end

    def unconfined_note
      return [] if unconfined.empty?

      ["#{Printable.line(unconfined.uniq.join(", "))} could not be confined here, or failed so, and ran unconfined, " \
        "outside all confinement: #{Confinement.exposure}; #{limits.describe(confined: false)}",
        *("before them, unconfined too, to prepare their copy: #{Printable.line(@replayed.uniq.join(", "))}" if @replayed.any?)]
    end

    def not_run_note
      return [] if @not_run.empty?

      ["#{Printable.line(@not_run.uniq.join(", "))} could not be confined here and was not run"]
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
      said = "it had not started when its time ran out" if outcome.timed_out?
      "The check never started: its confinement could not be set up (#{said}), so nothing is known " \
        "about the code."
    end
  end
end
