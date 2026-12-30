# frozen_string_literal: true

module Reanimator
  # Proposes a proven change to a repository its user can write to: a branch,
  # one commit and a pull request, all made by GitHub through the user's gh.
  # No checkout of the project takes part, so no hook or setting of it runs
  # where the user's login is.
  class PullRequest
    BRANCH = "reanimate/bring-back"

    REFERENCE = "mutation($repository: ID!, $name: String!, $oid: GitObjectID!) { createRef(input: {repositoryId: $repository, name: $name, oid: $oid}) { ref { id } } }"
    COMMIT = "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }"
    OPEN = "mutation($input: CreatePullRequestInput!) { createPullRequest(input: $input) { pullRequest { url } } }"

    # @param source [String] the project as it was fetched
    # @param draft [String] the project as it was proven
    def initialize(repository, source:, draft:, patch:, gh: GitHubRepository.method(:mutate))
      @repository = repository
      @source = source
      @draft = draft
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

      changes = file_changes
      head = @repository.head
      @gh.call(REFERENCE, repository: @repository.id, name: "refs/heads/#{BRANCH}", oid: head)
      @gh.call(COMMIT, input: {branch: {repositoryNameWithOwner: @repository.full_name, branchName: BRANCH}, expectedHeadOid: head,
                               message: {headline: title}, fileChanges: changes})
      @gh.call(OPEN, input: {repositoryId: @repository.id, baseRefName: @repository.default_branch, headRefName: BRANCH, title: title, body: body})
        .dig("createPullRequest", "pullRequest", "url")
    end

    private

    # GitHub is given whole files, and no way to say that one is a program or
    # a link, so a change to one of those is left to a person.
    def file_changes
      paths = @patch.files.map(&:first)
      odd = paths.find { |path| [@source, @draft].any? { |root| File.join(root, path).then { |file| File.symlink?(file) || (File.file?(file) && File.executable?(file)) } } }
      raise RepositoryError, "#{odd} is a program or a link, which cannot be proposed this way yet." if odd

      kept, gone = paths.partition { |path| File.file?(File.join(@draft, path)) }
      {additions: kept.map { |path| {path: path, contents: [File.binread(File.join(@draft, path))].pack("m0")} }, deletions: gone.map { |path| {path: path} }}
    end
  end
end
