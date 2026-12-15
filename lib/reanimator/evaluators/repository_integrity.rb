# frozen_string_literal: true

module Reanimator
  module Evaluators
    # A native evaluator for preserve/legacy repositories: attests that source
    # remains readable with intact history. It only inspects git metadata, so
    # it runs even in the non-executing baseline - a preserved artifact can be
    # proven readable without running a single line of its code.
    class RepositoryIntegrity < Base
      def call
        metadata = repository.metadata
        if metadata.shallow?
          # Intact is exactly what a truncated history cannot show.
          result(:missing_evidence,
            detail: "Git history is shallow, so its integrity cannot be attested. " \
                    "Fetch full history (in GitHub Actions, actions/checkout with fetch-depth: 0).")
        elsif metadata.has_git? && metadata.last_activity.nil?
          # No commits, or a last commit whose date git would not give us.
          result(:missing_evidence, detail: "No commit could be read from the git repository, so there is no history to attest.")
        elsif metadata.has_git?
          result(:verified,
            detail: "Git history is intact (#{metadata.commit_count || "unknown"} commits, " \
                    "last activity #{metadata.last_activity&.strftime("%Y-%m-%d") || "unknown"}).")
        else
          result(:missing_evidence, detail: "No git history found; source integrity cannot be attested.")
        end
      end
    end
  end
end
