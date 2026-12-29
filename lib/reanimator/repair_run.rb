# frozen_string_literal: true

require "fileutils"

module Reanimator
  # Orchestrates one bounded repair, end to end, without writing to the
  # repository (specification section 11 repair rung, section 17 run). The flow
  # is: baseline to find a failing obligation, check the permission model,
  # route to a ready agent, let it propose a patch in an isolated workspace,
  # apply that patch to a *separate* clean copy, re-evaluate independently, and
  # only then materialize a proposed draft PR. Every exit is a recorded {Run}.
  class RepairRun
    REQUIRED_CAPABILITIES = [Agents::Capability::PATCH, Agents::Capability::REPOSITORY_EDIT].freeze
    EDITABLE = ["lib/**", "app/**", "*.rb"].freeze

    def initialize(contract, provider: :local, task_class: :patch_dependency, trigger: "user request")
      @contract = contract
      @provider = provider.to_sym
      @task_class = task_class.to_sym
      @trigger = trigger
    end

    # @return [Run]
    def run
      # Checked before anything executes: nothing is repaired against a
      # contract that may be missing the obligation the repair must keep.
      return record(:safe_stop, reason: incomplete_reason) unless @contract.discovery.complete?

      pre = BaselineRunner.new(@contract, execute: true).run
      # A baseline that never ran has no failures to find; reading that as
      # "all required criteria pass" would turn a refusal into a clean bill.
      return record(:safe_stop, pre: pre, reason: unexecuted_reason(pre)) unless pre.executed?

      target = pre.first_failing_required_criterion
      unless target
        # Nothing failed, but "nothing to repair" is not "healthy" while a
        # required criterion is still unproven - that needs a human, not a no-op.
        return record(:escalation, pre: pre, reason: unproven_reason(pre)) if pre.needs_attention?

        return record(:no_op, pre: pre, reason: no_op_reason(pre))
      end

      resolution = PermissionModel.new(@contract).resolve(@task_class)
      unless resolution.permits?(:repair)
        return record(:escalation, pre: pre, objective: target,
          reason: "Repair is not enabled for #{@task_class} (max autonomy #{resolution.max_action}); enable repair to proceed.")
      end

      decision = route
      unless decision.selected?
        return record(:safe_stop, pre: pre, objective: target, reason: "No ready agent. #{decision.explanation}")
      end

      attempt(pre, target, decision.profile)
    end

    private

    def attempt(pre, target, profile)
      adapter = Agents.for(profile.connection)
      workspace = Isolation.copy(@contract.repository.path, secrets: @contract.secrets)
      begin
        task = build_task(target, workspace, pre)
        result = adapter.repair(task)
        unless result.structured?
          return record(:safe_stop, pre: pre, objective: target, provider: adapter.provider,
            reason: result.message || "The agent produced no structured plan and patch.")
        end

        breach = result.patch.paths.reject { |path| task.may_edit?(path) }
        unless breach.empty?
          return record(:escalation, pre: pre, objective: target, provider: adapter.provider,
            reason: "Refused: the patch touches protected or out-of-scope paths: #{breach.join(", ")}.")
        end

        verify(pre, target, adapter, result)
      ensure
        FileUtils.remove_entry(workspace, true)
      end
    end

    def verify(pre, target, adapter, result)
      before, post = evaluate_isolated(result.patch)
      refusal = refusal_of(target, pre, before, post)
      if refusal.nil?
        change = ProposedChange.new(
          obligation: obligation(target), patch: result.patch, plan: result.plan,
          pre_state: pre.state.to_sym, post_state: post.state.to_sym
        )
        record(:draft_pr, pre: pre, post: post, objective: target, provider: adapter.provider,
          proposed_change: change, cost: result.cost_usd, tools: result.tool_use)
      else
        record(:report, pre: pre, post: post, objective: target, provider: adapter.provider,
          cost: result.cost_usd, reason: "#{refusal}; not proposing a change.")
      end
    end

    # Apply the patch to a fresh, clean copy and grade it there - never in the
    # agent's workspace (verifier isolation, section 09). The contract is read
    # from that copy before the patch as well: a copy has no git history and no
    # declared secrets, so what is inferred or found there can differ from the
    # checkout with no help from the patch.
    # @return [Array(Baseline, Baseline)] the copy without the patch, where
    #   nothing was run, and with it
    def evaluate_isolated(patch)
      Isolation.copy(@contract.repository.path, secrets: @contract.secrets) do |eval_dir|
        before = BaselineRunner.new(contract_in(eval_dir)).run
        patch.apply(eval_dir)
        [before, BaselineRunner.new(contract_in(eval_dir), execute: true, checkout: @contract.repository.path).run]
      end
    end

    def contract_in(dir) = EffectivePolicyResolver.new(Repository.at(dir)).resolve

    # Honest about what a no-op means: everything required passes, or what
    # does not is beyond Reanimator for now and no repair could change it.
    def no_op_reason(pre)
      gap = pre.proof_gap
      return "Nothing to repair, but nothing is proven either. #{gap}" if gap

      waiting = pre.unresolved_required.map { |r| r.criterion.id }
      return "All required criteria pass; no repair is needed." if waiting.empty?

      "Nothing to repair. Still unproven, because Reanimator cannot establish the proof yet: #{waiting.join(", ")}."
    end

    def unproven_reason(pre)
      ids = pre.escalations.map { |r| r.criterion.id }.join(", ")
      "Nothing failed to repair, but required criteria are unproven: #{ids}. A repair cannot prove them; a human must."
    end

    def unexecuted_reason(pre)
      why = pre.execution_refused? ? pre.boundary.refusal : "execution is disabled (allow_execution is false)"
      "Repair needs an executed baseline, and none ran: #{why}."
    end

    def incomplete_reason
      "Repair needs the whole contract, and discovery did not finish: #{@contract.discovery.failure_summary}."
    end

    # Why the patch is not proposed, or nil. A check can be turned green by
    # weakening it, so the contract after the patch must prove no less than
    # the one before (ADR-014), and what was verified must still be.
    # @param before [Baseline] the copy's without the patch, read-only
    def refusal_of(target, pre, before, post)
      return "The repair did not independently verify" unless post.result_for(target.id)&.verified?
      return "The repaired copy's contract could not be read in full" unless [before, post].all? { |baseline| baseline.contract.discovery.complete? }

      weaker = DriftDetector.between(ContractSnapshot.of(before.contract), ContractSnapshot.of(post.contract)).policy_changes
      return "The repair may leave less proven: #{weaker.map(&:summary).join("; ")}" if weaker.any?

      broken = (pre.verified_required_ids & provable_in_copy(before)) - ids_with(post, :verified)
      "The repair fixed #{target.id} but #{broken.join(", ")} no longer passes" if broken.any?
    end

    # The criteria that a copy can answer for: what an inspection already found
    # there without the patch, and the commands. A copy has no git history, no
    # declared secret and no link that leads out, and no patch changes that.
    def provable_in_copy(before) = ids_with(before, :verified, :planned)

    def ids_with(baseline, *statuses) = baseline.results.select { |result| statuses.include?(result.status) }.map { |result| result.criterion.id }

    # Readiness is *proven*, not assumed: the provider is commissioned against a
    # disposable fixture and its verdict (ready/degraded/incompatible/unavailable)
    # decides eligibility. Only a commissioned-ready provider is routed to; any
    # other verdict fails closed to a safe stop.
    def route
      adapter = Agents.for(connection)
      readiness = Commissioning::Test.new(adapter).run.readiness
      profile = AgentProfile.from_adapter(adapter, readiness: readiness)
      Routing::Router.new([profile]).select(required_capabilities: REQUIRED_CAPABILITIES, task_class: @task_class)
    end

    def build_task(target, workspace, pre)
      Agents::RepairTask.new(
        objective: target, workspace: workspace, evidence: pre,
        constraints: Agents::Constraints.new(
          allowed_paths: EDITABLE, protected_paths: @contract.protected_paths,
          max_cost_usd: connection.max_cost_usd, code_egress: Agents.for(connection).code_egress
        )
      )
    end

    def obligation(target)
      Obligation.new(
        repository: @contract.repository, policy_version: @contract.policy_version,
        target: target, trigger: @trigger, task_class: @task_class
      )
    end

    def connection
      @connection ||=
        if @provider == :local
          AgentConnection.local
        else
          AgentConnection.new(provider: @provider, credentials_ref: Reanimator::CREDENTIAL_REFS[@provider])
        end
    end

    def record(outcome, pre: nil, post: nil, objective: nil, provider: nil, proposed_change: nil, cost: 0.0, tools: [], reason: nil)
      Run.new(
        outcome: outcome, repository: @contract.repository, policy_version: @contract.policy_version,
        trigger: @trigger, objective: objective, provider: provider, access: {tools: tools},
        pre_state: pre&.state&.to_sym, post_state: post&.state&.to_sym,
        cost_usd: cost, proposed_change: proposed_change, reason: reason, mode: Baseline.modes(pre, post)
      )
    end
  end
end
