# frozen_string_literal: true

RSpec.describe Reanimator::PullRequest do
  let(:was) { {"a.rb" => "1\n", "gone" => "x\n", "test/a_test.rb" => "assert a\n"} }
  let(:now) { {"a.rb" => "2\n", "new.rb" => "é\n", "test/a_test.rb" => "assert a\nassert b\n"} }
  let(:patch) { Reanimator::ProjectPatch.new(make_repo(files: was), make_repo(files: now)) }
  let(:calls) { [] }

  def repository(permission: "ADMIN", branches: [])
    Reanimator::GitHubRepository.new({"id" => "R1", "nameWithOwner" => "me/widget", "viewerPermission" => permission, "refs" => {"nodes" => branches.map { |name| {"name" => name} }},
                                      "defaultBranchRef" => {"name" => "main", "target" => {"oid" => "abc"}}})
  end

  def propose(repository, title: "T", body: "B")
    gh = lambda do |query, **variables|
      calls << [query[/createRef|createCommitOnBranch|createPullRequest/], variables]
      {"createPullRequest" => {"pullRequest" => {"url" => "https://github.com/me/widget/pull/1"}}}
    end
    described_class.new(repository, patch: patch, gh: gh).open(title: title, body: body)
  end

  it "has GitHub make a branch, one commit on what was read, and a pull request" do
    expect(propose(repository)).to eq("https://github.com/me/widget/pull/1")
    expect(calls.map(&:first)).to eq(%w[createRef createCommitOnBranch createPullRequest])
    expect(calls[0].last).to include(oid: "abc", name: "refs/heads/reanimate/bring-back")
    commit = calls[1].last[:input]
    expect(commit[:expectedHeadOid]).to eq("abc")
    expect(commit[:fileChanges][:additions].to_h { |file| [file[:path], file[:contents].unpack1("m0").force_encoding("UTF-8")] }).to eq(now)
    expect(commit[:fileChanges][:deletions]).to eq([{path: "gone"}])
    expect(calls[2].last[:input]).to include(baseRefName: "main", title: "T", body: "B")
  end

  it "touches nothing where it may not write, or has one open already" do
    expect { propose(repository(permission: "READ")) }.to raise_error(Reanimator::RepositoryError, /cannot write/)
    expect { propose(repository(branches: ["bring-back"])) }.to raise_error(Reanimator::RepositoryError, /already has a branch/)
    expect(calls).to eq([])
  end

  it "says the numbers of each set before and after, where there is more than one" do
    attempt = ->(*counts) { Reanimator::Workbench::Attempt.new("x", :passed, counts.map { |count| "ℹ tests #{count}\n" }.join, 9) }
    about = lambda do |before, after|
      Reanimator::Reports::Proposal.new(Reanimator::ProjectPatch.new(make_repo(files: {"scripts/suites.json" => "1"}), make_repo(files: {"scripts/suites.json" => "2"})), notes: [], ecosystem: Reanimator::Ecosystem::ALL.last,
        proof: after, test: "npm test", discovery: nil, unchanged: before).render
    end
    expect(about[attempt[2, 3], attempt[2, 3]]).to include("the failing run showed sets of 2, 3 tests; with it, it runs sets of 2, 3 tests.", "likely to decide which tests run, so look at them too: `scripts/suites.json`", "Any file of a change can decide which tests run")
    expect(about[attempt[3], attempt[3]]).to include("the failing run showed 3 tests; with it, it runs 3 tests.")
    expect(about[attempt[], attempt[3, 4]]).to include("no number of tests was seen; with it, it runs sets of 3, 4 tests.")
    expect(about[attempt[], attempt[]]).to include("no number of tests was seen; with it, none could be read either.")
  end

  # GitHub finds mentions, issues and addresses even where their marks are
  # escaped, but not in code, so all of it is one code span.
  it "keeps an agent's words and a project's names in code that they cannot end, and short" do
    report = Reanimator::Reports::Proposal.allocate
    plain = ->(text) { report.send(:plain, text) }
    expect(plain["ask @octocat, Fixes GH-1"]).to eq("`ask @octocat, Fixes GH-1`")
    expect(plain["a ``` @b `"]).to eq("```` a ``` @b ` ````")
    expect(plain["`@b"]).to eq("`` `@b ``")
    expect(plain["a\n\n@b\u202Ec"]).to eq("`a @b<U+202E>c`")
    expect([plain[""], plain[" "], plain["x" * 9_000].length < 500]).to eq(["(nothing)", "(nothing)", true])
  end

  it "asks GitHub for nothing when what it would say is too long" do
    expect { propose(repository, body: "x" * 70_000) }.to raise_error(Reanimator::RepositoryError, /longer than GitHub takes/)
    expect(calls).to eq([])
  end

  describe Reanimator::ProvenChanges do
    let(:kept) { described_class.new(repository, directory: make_repo) }

    it "keeps a change whole, and applies it only to what it was made for" do
      kept.keep(patch, ["a note\e[2J"])
      copy = make_repo(files: was)
      kept.apply(copy)
      expect(Reanimator::ProjectPatch.new(copy, make_repo(files: now))).to be_empty
      expect(kept.notes).to eq(["a note[2J"])
      [was.merge("a.rb" => "moved on\n"), was.merge("new.rb" => "taken"), was.except("gone")].each do |files|
        untouched = make_repo(files: files)
        expect { kept.apply(untouched) }.to raise_error(Reanimator::RepositoryError, /is not what it was/)
        expect(File.read(File.join(untouched, "a.rb"))).to eq(files["a.rb"])
      end
    end

    it "keeps them in the account's own home where HOME leads nowhere certain" do
      stub_const("ENV", ENV.to_h.except("XDG_STATE_HOME").merge("HOME" => "rel"))
      allow(Etc).to receive(:getpwuid).and_return(Struct.new(:dir).new("/home/me"), nil)
      expect(described_class.directory).to eq("/home/me/.local/state/reanimate")
      expect { described_class.directory }.to raise_error(Reanimator::RepositoryError, /Set it/)
    end

    it "takes nothing from a file that was tampered with" do
      kept.keep(patch, [])
      [{"path" => ".github/workflows/x.yml", "was" => nil, "now" => "eA=="}, {"path" => "../x", "was" => nil, "now" => "eA=="}, {"path" => 5}, "x"].each do |file|
        File.write(kept.file, JSON.generate("files" => [file]))
        expect { kept.apply(make_repo(files: was)) }.to raise_error(Reanimator::RepositoryError), file.inspect
      end
      File.write(kept.file, "not json")
      expect { kept.apply(make_repo(files: was)) }.to raise_error(Reanimator::RepositoryError, /cannot be read/)
    end
  end

  it "refuses a kept change that was edited to check less" do
    check = ->(text) { Reanimator::Reanimate.refuse_forbidden(Reanimator::ProjectPatch.new(make_repo(files: was), make_repo(files: text ? now.merge("test/a_test.rb" => text) : now.except("test/a_test.rb")))) }
    expect { check["assert a\nassert b\n"] }.not_to raise_error
    ["", "skip\nassert a\n", "assert true\n", nil].each { |text| expect { check[text] }.to raise_error(Reanimator::RepositoryError, /checks, or skips/), text.inspect }
  end

  it "says how it was proven, what was not tried, and nothing that Markdown would act on" do
    ruby = Reanimator::Ecosystem::ALL.first
    discovery = Reanimator.discover(make_repo(files: {"Gemfile" => "", ".github/workflows/ci.yml" => "on: push\njobs:\n  t:\n    runs-on: x\n    strategy: {matrix: {ruby: ['2.7', '3.4']}}\n    steps: [{run: rake}]\n"}))
    text = Reanimator::Reports::Proposal.new(patch, notes: ["see [x](http://evil) @someone <img src=x> #12"], ecosystem: ruby, proof: Reanimator::Workbench::Attempt.new("x", :passed, "33 runs, 62 assertions, 0 failures, 0 errors, 2 skips", 60), test: "bundle exec rake test", discovery: discovery).render
    expect(text).to include("`bundle exec rake test`, of 31 tests, 2 more skipped here, passed 60 times in a row", "- `a.rb` (+1 -1)", "- `new.rb` (+1 -0)", "0 lines of them were removed", "Not tried: `2.7`, which", "`test/a_test.rb`", "- `see [x](http://evil) @someone <img src=x> #12`")
  end
end
