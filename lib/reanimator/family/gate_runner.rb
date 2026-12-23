# frozen_string_literal: true

module Reanimator
  class Family
    # Evaluates a family's gates (specification section 10). A candidate change
    # upstream can trigger downstream checks "without opening changes in
    # downstream repositories", so every check runs read-only, bounded, and in
    # a disposable copy of the downstream member - never in its working tree.
    #
    # Execution is opt-in exactly as it is for a baseline: by default the runner
    # reports what it *would* prove, so the graph is useful before anyone grants
    # the right to run anything. When it does run, the check is held inside
    # the downstream member's {ExecutionBoundary}, as its own baseline would be.
    class GateRunner
      # A downstream member proves itself with its smoke script when it has one
      # (the section 10 example uses bin/smoke), else its discovered tests.
      SMOKE_SCRIPTS = ["bin/smoke", "bin/doctor", "script/smoke"].freeze

      attr_reader :family, :execute, :timeout

      def initialize(family, execute: false, timeout: nil)
        @family = family
        @execute = execute
        @timeout = timeout || Reanimator.configuration.command_timeout
      end

      # @return [Array<GateResult>]
      def run
        family.gates.map { |gate| evaluate(gate) }
      end

      private

      def evaluate(gate)
        member = family.member(gate.requires_repository)
        return missing(gate, "#{gate.requires_repository} is not a member of family #{family.id}.") unless member
        return missing(gate, "No local checkout known for #{gate.requires_repository}.") unless member.path

        check = gate.check || discover_check(member)
        return missing(gate, "No proof command found in #{gate.requires_repository}; the edge is unverifiable.") unless check

        return planned(gate, check) unless execution_allowed?

        run_check(gate, member, check)
      end

      def run_check(gate, member, check)
        boundary = boundary_of(member)
        return result(gate, :skipped, mode: boundary.mode, detail: "Not run in #{member.full_name}: #{boundary.refusal}.") if boundary.refused?

        outcome = Isolation.copy(member.path, secrets: boundary.secrets, links_out: boundary.links_out(member.path)) do |workspace|
          boundary.run(check, workspace: workspace, origin: member.path, timeout: timeout)
        end

        if outcome.refused
          result(gate, :error, detail: "#{check} in #{member.full_name}: #{outcome.refused}", duration: outcome.duration, mode: boundary.mode)
        elsif outcome.success?
          result(gate, :verified, detail: "#{check} passed in #{member.full_name}.", duration: outcome.duration, mode: boundary.mode)
        elsif (unproven = boundary.unproven(outcome))
          result(gate, :error, detail: "#{check} in #{member.full_name}: #{unproven}", duration: outcome.duration, mode: boundary.mode)
        else
          reason = outcome.timed_out? ? "timed out after #{timeout}s" : "failed"
          result(gate, :failed, detail: "#{check} #{reason} in #{member.full_name}.", duration: outcome.duration, mode: boundary.mode)
        end
      end

      # The downstream member's own proof command: a smoke script if present,
      # otherwise whatever discovery says it runs for tests.
      def discover_check(member)
        repository = Repository.at(member.path)
        smoke = SMOKE_SCRIPTS.find { |script| repository.exist?(script) }
        return smoke if smoke

        Discovery.new(repository).run.discovered_commands[:tests]
      rescue RepositoryError
        nil
      end

      # The member's own boundary, from its effective contract. A member whose
      # contract cannot be resolved is held to strict - unknown means deny,
      # not allow.
      def boundary_of(member)
        contract = begin
          EffectivePolicyResolver.new(Repository.at(member.path)).resolve
        rescue Error
          nil
        end
        contract ? ExecutionBoundary.for_contract(contract) : ExecutionBoundary.for(SecurityPosture[:strict])
      end

      def execution_allowed?
        Reanimator.configuration.execution_permitted?(execute)
      end

      def planned(gate, check)
        result(gate, :planned, mode: (ExecutionBoundary::DISABLED if execute), detail: "Would run #{check} in #{gate.requires_repository}.")
      end

      def missing(gate, detail)
        result(gate, :missing_evidence, detail: detail)
      end

      def result(gate, status, detail: nil, duration: nil, mode: nil)
        GateResult.new(
          gate: gate, status: status, detail: Printable.text(detail), duration: duration, mode: mode,
          relationship: family.relationship_between(gate.on, gate.requires_repository)
        )
      end
    end
  end
end
