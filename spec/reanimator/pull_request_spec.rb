# frozen_string_literal: true

RSpec.describe Reanimator::PullRequest do
  let(:place) do
    File.realpath(make_repo(files: {"source/a.rb" => "1\n", "source/gone" => "x\n", "source/test/a_test.rb" => "assert a\n", "draft/a.rb" => "2\n", "draft/new.rb" => "é\n", "draft/test/a_test.rb" => "assert a\n"}))
  end
  let(:source) { "#{place}/source" }
  let(:draft) { "#{place}/draft" }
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
    described_class.new(repository, source: source, draft: draft, patch: Reanimator::ProjectPatch.new(source, draft), gh: gh).open(title: title, body: body)
  end

  it "has GitHub make a branch, one commit on what was read, and a pull request" do
    expect(propose(repository)).to eq("https://github.com/me/widget/pull/1")
    expect(calls.map(&:first)).to eq(%w[createRef createCommitOnBranch createPullRequest])
    expect(calls[0].last).to include(oid: "abc", name: "refs/heads/reanimate/bring-back")
    commit = calls[1].last[:input]
    expect(commit[:expectedHeadOid]).to eq("abc")
    expect(commit[:fileChanges][:additions].to_h { |file| [file[:path], file[:contents].unpack1("m0").force_encoding("UTF-8")] }).to eq("a.rb" => "2\n", "new.rb" => "é\n")
    expect(commit[:fileChanges][:deletions]).to eq([{path: "gone"}])
    expect(calls[2].last[:input]).to include(baseRefName: "main", title: "T", body: "B")
  end

  it "touches nothing where it may not write, has one open already, or cannot say what a file is" do
    expect { propose(repository(permission: "READ")) }.to raise_error(Reanimator::RepositoryError, /cannot write/)
    expect { propose(repository(branches: ["bring-back"])) }.to raise_error(Reanimator::RepositoryError, /already has a branch/)
    File.chmod(0o755, "#{draft}/a.rb")
    expect { propose(repository) }.to raise_error(Reanimator::RepositoryError, /a.rb is a program/)
    expect(calls).to eq([])
  end

  it "takes a saved patch only where it fits, and only for what Reanimator proposes" do
    File.write("#{place}/good", "- a note\n- [x](http://evil) @someone\n\n#{Reanimator::ProjectPatch.new(source, draft).text}")
    copy = "#{place}/copy"
    FileUtils.cp_r(source, copy)
    Reanimator::ProjectPatch.apply("#{place}/good", copy)
    expect([File.read("#{copy}/a.rb"), File.exist?("#{copy}/gone")]).to eq(["2\n", false])
    expect { Reanimator::ProjectPatch.apply("#{place}/good", copy) }.to raise_error(Reanimator::RepositoryError, /does not fit/)
    expect(Reanimator::Reanimate.notes_in("#{place}/good")).to eq(["a note", "[x](http://evil) @someone"])

    File.write("#{place}/ci", "diff --git a/.github/workflows/x.yml b/.github/workflows/x.yml\nnew file mode 100644\n--- /dev/null\n+++ b/.github/workflows/x.yml\n@@ -0,0 +1 @@\n+on: push\n")
    expect { Reanimator::ProjectPatch.apply("#{place}/ci", copy) }.to raise_error(Reanimator::RepositoryError, /does not propose/)
    File.write("#{place}/out", "diff --git a/../x b/../x\nnew file mode 100644\n--- /dev/null\n+++ b/../x\n@@ -0,0 +1 @@\n+x\n")
    expect { Reanimator::ProjectPatch.apply("#{place}/out", copy) }.to raise_error(Reanimator::RepositoryError)
    expect(File.exist?("#{place}/x")).to be(false)
  end

  it "refuses a saved patch that was edited to check less" do
    expect { Reanimator::Reanimate.refuse_weaker(source, draft) }.not_to raise_error
    ["", "skip\nassert a\n"].each do |text|
      File.write("#{draft}/test/a_test.rb", text)
      expect { Reanimator::Reanimate.refuse_weaker(source, draft) }.to raise_error(Reanimator::RepositoryError, /check less/)
    end
    File.delete("#{draft}/test/a_test.rb")
    expect { Reanimator::Reanimate.refuse_weaker(source, draft) }.to raise_error(Reanimator::RepositoryError, /check less/)
  end

  it "says how it was proven, what was not tried, and nothing that Markdown would act on" do
    File.write("#{draft}/test/a_test.rb", "assert a\nassert b\n")
    ruby = Reanimator::Ecosystem::ALL.first
    discovery = Reanimator.discover(make_repo(files: {"Gemfile" => "", ".github/workflows/ci.yml" => "on: push\njobs:\n  t:\n    runs-on: x\n    strategy: {matrix: {ruby: ['2.7', '3.4']}}\n    steps: [{run: rake}]\n"}))
    text = Reanimator::Reports::Proposal.new(Reanimator::ProjectPatch.new(source, draft), notes: ["see [x](http://evil) @someone <img src=x> #12"], ecosystem: ruby, runs: 60, discovery: discovery).render
    expect(text).to include("60 times in a row", "Not tried: 2.7, which", "test/a\\_test.rb").or include("60 times in a row", "Not tried: 2.7, which", "test/a&#95;test.rb")
    expect(text).not_to match(/\]\(http:\/\/evil|@someone|<img| #12/)
  end
end
