# frozen_string_literal: true

module Reanimator
  module Evaluators
    # Runs a discovered or declared shell command and grades it by exit status.
    # In the default (non-executing) mode it reports what it *would* run, so a
    # user can see the plan before granting execution. When execution is
    # enabled the command is bounded by a hard timeout and held inside the
    # {ExecutionBoundary} - the posture's network rule, confinement to its
    # workspace, an environment allowlist and resource limits - or not run at
    # all when what the posture requires cannot be had here.
    class Command < Base
      def call
        return result(:missing_evidence, detail: "No command discovered for this check.") unless criterion.run

        unless execute
          return result(:planned, detail: "Would run: #{criterion.run}")
        end

        return result(:skipped, detail: "Not run: #{boundary.refusal}.") if boundary.refused?

        grade(boundary.run(criterion.run, workspace: execution_root, origin: repository.path, timeout: timeout))
      end

      private

      def grade(outcome)
        if outcome.refused # before all else: what it did proves nothing
          result(:error, detail: outcome.refused, evidence: tail(outcome.output), duration: outcome.duration)
        elsif outcome.timed_out?
          result(:failed, detail: "Timed out after #{timeout}s: #{criterion.run}", duration: outcome.duration)
        elsif outcome.success?
          result(:verified, detail: criterion.run, evidence: tail(outcome.output), duration: outcome.duration)
        elsif (unproven = boundary.unproven(outcome))
          result(:error, detail: unproven, evidence: tail(outcome.output), duration: outcome.duration)
        else
          result(:failed, detail: "Nonzero exit: #{criterion.run}", evidence: tail(outcome.output), duration: outcome.duration)
        end
      end
    end
  end
end
