# frozen_string_literal: true

module Reanimator
  # Proposes a proven change to a repository its user can write to: a branch,
  # one commit and a pull request, all made by GitHub through the user's gh.
  # No checkout of the project takes part, so no hook or setting of it runs
  # where the user's login is.
  class PullRequest
    BRANCH = "reanimate/bring-back"
    # GitHub takes 65,536 characters, and says so only after the branch is made.
    LONGEST = 65_000

    REFERENCE = "mutation($repository: ID!, $name: String!, $oid: GitObjectID!) { createRef(input: {repositoryId: $repository, name: $name, oid: $oid}) { ref { id } } }"
    COMMIT = "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }"
    OPEN = "mutation($input: CreatePullRequestInput!) { createPullRequest(input: $input) { pullRequest { url } } }"

    # @param patch [ProjectPatch] what was proven
    def initialize(repository, patch:, gh: GitHubRepository.method(:mutate))
      @repository = repository
      @patch = patch
      @gh = gh
    end

    # @param title [String]
    # @param body [String]
    # @return [String] its address
    # @raise [RepositoryError] when it cannot be opened; a branch may be left
    def open(title:, body:)
      raise RepositoryError, "You cannot write to #{@repository.full_name}, so nothing was proposed." unless @repository.writable?
      raise RepositoryError, "#{@repository.full_name} already has a branch #{BRANCH}. Finish or delete that one first." if @repository.branch?(BRANCH)

      raise RepositoryError, "what the pull request would say is longer than GitHub takes." if body.length > LONGEST

      changes = file_changes
      head = @repository.head
      @gh.call(REFERENCE, repository: @repository.id, name: "refs/heads/#{BRANCH}", oid: head)
      @gh.call(COMMIT, input: {branch: {repositoryNameWithOwner: @repository.full_name, branchName: BRANCH}, expectedHeadOid: head,
                               message: {headline: title}, fileChanges: changes})
      @gh.call(OPEN, input: {repositoryId: @repository.id, baseRefName: @repository.default_branch, headRefName: BRANCH, title: title, body: body})
        .dig("createPullRequest", "pullRequest", "url") || raise(RepositoryError, "GitHub did not say that it opened the pull request. Look at the branch #{BRANCH}.")
    end

    private

    # Whole files, as they were compared. A change to a link or a program never
    # gets here: {ProjectPatch} refuses those, as GitHub is told no file modes.
    def file_changes
      kept, gone = @patch.changes.partition(&:now)
      {additions: kept.map { |change| {path: change.path, contents: [change.now].pack("m0")} }, deletions: gone.map { |change| {path: change.path} }}
    end
  end
end
