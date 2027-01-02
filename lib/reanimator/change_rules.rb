# frozen_string_literal: true

module Reanimator
  # What a change to a stranger's project may not touch, and what about it a
  # person has to look at. Asked when an agent sends an edit, and once more of
  # the finished change, whoever made it.
  module ChangeRules
    # What CI services other than GitHub's are told by, in the root folder.
    # Any ending counts, as most read more than one.
    OTHER_CI = %r{\A(?:\.(?:travis|gitlab-ci|appveyor|drone|cirrus|woodpecker|taskcluster|zuul|scrutinizer|build|semaphore|teamcity|buildkite|circleci|builds|tekton|azuredevops|azure-pipelines|gitlab|gitea|forgejo)
      |appveyor|azure-pipelines|bitbucket-pipelines|circle|wercker|codefresh|bitrise|buddy|cloudbuild|buildspec|Jenkinsfile)(?:\.(?:ya?ml|star|jsonnet|json|groovy))?(?:/|\z)}xi
    # What deploys it, or runs where someone opens it.
    ELSEWHERE = %r{\A(?:netlify\.toml|vercel\.json|render\.ya?ml|fly\.toml|\.readthedocs\.ya?ml|\.pre-commit-config\.ya?ml|lefthook\.ya?ml|\.(?:husky|envrc|claude|cursor|vscode|idea|devcontainer|devcontainer\.json|mcp\.json))(?:/|\z)}i
    # Files whose change would change what is proven, or run elsewhere.
    OFF_LIMITS = Regexp.union(%r{\A(?:\.git/|\.github/|\.reanimator)|(?:\A|/)(?:CODEOWNERS|\.gitattributes|\.gitmodules)\z|(?:\A|/)node_modules/}i, OTHER_CI, ELSEWHERE)
    # Made by a tool, in any language and folder.
    LOCKFILES = %r{(?:\A|/)(?:[^/]*gemfile\.lock|gems\.locked|Cargo\.lock|package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?|deno\.lock|composer\.lock|poetry\.lock|Pipfile\.lock|uv\.lock|go\.sum)\z}i
    # What a test is compared with, written by its runner.
    SNAPSHOTS = %r{(?:\A|/)__snapshots__/|\.snap(?:shot)?\z}i
    TESTS = %r{#{SNAPSHOTS}|(?:\A|/)(?:tests?|specs?|__tests__|e2e|cypress)/|\Afeatures/|\.feature\z|(?:\A|/)(?:tests?|specs?)(?:[._-][^/]*)?\z|[._-](?:tests?|specs?)\.\w+\z}i
    # A test that lives in a file of another name.
    TEST_CODE = /(?<![.\w])(?:(?:describe|it|test)\(\s*["'`]|expect\()|^\s*assert_\w+/
    # The common ways to say what must hold, and to leave a test out. A list,
    # so not all of them: what a person is told of it says as much.
    CHECKS = /(?<![:\w])(?:assert\w*|refute\w*|expect\w*|is_expected|are_expected|should\w*|must_\w+|wont_\w+|debug_assert\w*)\b|\.(?:to|not_to|to_not)\b|\.(?:to|not|resolves|rejects)[A-Z.]|\b(?:it|test|specify|scenario|example)\b\s*[("'{]|\bdef test_|#\[(?:\w+::)?test\b|#\[should_panic|\bt\.\w+\(/
    RUST_TESTS = "test|rstest|case|test_case|test_matrix|quickcheck|wasm_bindgen_test"
    # Source that holds its tests too, as Rust's does: only what nothing but a
    # test says, and the lines that bring other files in, with their tests.
    SOURCE_CHECKS = /\b(?:debug_)?assert\w*!|#\[(?:\w+::)?(?:#{RUST_TESTS})\b|#\[should_panic|^\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+\w+\s*;/
    SOURCE_SKIPS = /#\[ignore|#\[cfg\(|```\s*(?:ignore|no_run|text|compile_fail)/
    SOURCE_TESTS = %r{#\[(?:\w+::)?(?:#{RUST_TESTS})\b|^\s*/\*!|#\[cfg\(\s*test\b|^\s*//[/!]\s*```}
    # Not Rust's `///` and `//!`, whose examples are run as tests.
    COMMENT = %r{\A\s*(?:#(?!\[)|//(?![/!]))}
    # What only brings a library in, whatever it is called.
    IMPORT = /\A\s*(?:import\b(?!\s*\()[^;]*;?|(?:const|let|var)\s[^=]*=\s*require\([^()]*\)(?:\.\w+)*;?|require(?:_relative)?[ (]\s*['"][^'"]*['"]\s*\)?;?|(?:pub\s+)?use\s[^;]*;)\s*\z/
    # Where tests can live beside the code.
    HOLDS_TESTS = /#{TESTS}|\.rs\z/i
    # What a person need not be pointed to: source where source usually is, and
    # what names or fixes dependencies. Anything else can decide which tests
    # run - a script, a setting, a list of files - and no list of those ends.
    ORDINARY = %r{\A(?:(?:crates|packages|gems|apps)/[^/]+/)?(?:lib|src|app)/(?!tasks/).*\.(?:rb|rs|[cm]?[jt]sx?|c|h|cc|cpp|hpp)\z|(?:\A|/)(?:[^/]+\.gemspec|Gemfile)\z|\.(?:md|txt)\z|(?:\A|/)LICEN[CS]E\z}i
    RUNS_TESTS = %r{(?:\A|/)(?:[^/]*\.(?:conf(?:ig)?|setup)\.\w+|setupTests\.\w+|[^/]+\.rake)\z}i
    SKIPS = /\b(?:skip\w*|xit|xdescribe|xcontext|xtest|pending|omit)\b|\.(?:skip|only|todo)\b|#\[ignore|#\[cfg\(/
    # Leaves early, which skips what follows where there are checks.
    LEAVES = /^\s*(?:return|next|exit)\b/

    # @param was [String, nil] what the file held before
    def self.test_code?(path, was)
      return true if path.match?(TESTS)

      was.to_s.dup.force_encoding(Encoding::UTF_8).scrub.match?(path.end_with?(".rs") ? SOURCE_TESTS : TEST_CODE)
    end

    # What a person has to be told of a changed file.
    # @return [Symbol, nil] :tests where it holds or held tests, :runs where it
    #   can decide which tests run
    def self.look(path, was, now)
      return :tests if test_code?(path, was) || test_code?(path, now)

      :runs if !(path.match?(ORDINARY) || path.match?(LOCKFILES)) || path.match?(RUNS_TESTS)
    end

    # Whether a change to this file is held against what it checked.
    def self.guarded?(path, was) = path.match?(HOLDS_TESTS) || test_code?(path, was)

    # A check can go on for lines, as `eq(` does: until its brackets close, all
    # of it counts.
    # @return [Hash{String=>Integer}]
    def self.checks_in(text, pattern = CHECKS)
      open = 0
      text.lines.select { |line|
        inside = open.positive?
        counts = inside || (line.match?(pattern) && !line.match?(COMMENT) && !line.match?(IMPORT))
        open = [open + line.count("([{") - line.count(")]}"), 0].max if counts
        counts && !line.strip.empty?
      }.map { |line| line.strip.sub(/\Apub(?:\([^)]*\))?\s+(?=mod\b)/, "") }.tally
    end

    # Whether a line of a test file that checks something is gone or reads
    # otherwise, or more is skipped. New checks are welcome.
    # @param path [String, nil] to tell a test file from source with tests in it
    def self.weaker?(before, after, path: nil)
      return !before.lines(chomp: true).tally.all? { |line, count| after.lines(chomp: true).count(line) >= count } if path&.match?(SNAPSHOTS)

      source = path&.end_with?(".rs") && !path.match?(TESTS)
      checks, skips = source ? [SOURCE_CHECKS, SOURCE_SKIPS] : [CHECKS, SKIPS]
      was, now = [before, after].map { |text| checks_in(text, checks) }
      skips = Regexp.union(skips, LEAVES) if was.any? && !source
      was.any? { |line, count| now[line].to_i < count } || after.scan(skips).size > before.scan(skips).size
    end
  end
end
