# frozen_string_literal: true

require "stringio"

RSpec.describe Reanimator::Reanimate do
  let(:project) { make_repo(files: {"widget.gemspec" => "old", "test/a_test.rb" => "assert a\n"}) }
  let(:state) { make_repo }
  let(:opened) { [] }

  # A terminal that answers from a list.
  def talk(*answers, **options)
    input = StringIO.new(answers.map { |answer| "#{answer}\n" }.join)
    input.define_singleton_method(:tty?) { true }
    Reanimator::Conversation.new(input: input, output: StringIO.new, **options)
  end

  # What a run says, with the containers, the agent and GitHub stood in for.
  def run(talk, works: false, permission: "ADMIN", branches: [], published: nil, steady: true, secret: false)
    data = {"id" => "R", "nameWithOwner" => "me/widget", "viewerPermission" => permission, "isPrivate" => secret, "licenseInfo" => {"spdxId" => "MIT"}, "issues" => {"totalCount" => 0}, "pullRequests" => {"totalCount" => 0, "nodes" => []},
            "refs" => {"nodes" => branches.map { |name| {"name" => name} }}, "root" => {"entries" => [{"name" => "widget.gemspec"}, {"name" => "test"}]},
            "defaultBranchRef" => {"name" => "main", "target" => {"oid" => "abc", "history" => {"nodes" => [{"committedDate" => "2023-01-19T00:00:00Z", "messageHeadline" => "x", "author" => {"name" => "Ann"}}]}}}}
    repository = Reanimator::GitHubRepository.new(data)
    from = project
    repository.define_singleton_method(:fetch) { |into| into.tap { FileUtils.cp_r(from, into) } }
    allow(Reanimator::Workbench).to receive(:new) do |place, **|
      bench = Object.new
      bench.define_singleton_method(:source) { place }
      bench.define_singleton_method(:attempt) do |name, repeat: false, **, &block|
        block&.call(place)
        fixed = works || (File.read(File.join(place, "widget.gemspec")) == "new" && (steady || !repeat))
        Reanimator::Workbench::Attempt.new(name, fixed ? :passed : :test, "LoadError", repeat ? 60 : 1)
      end
      bench
    end
    agent = instance_double(Reanimator::TextAgent::Claude, name: "claude", ask: '{"why": "It moved.", "edits": [{"path": "widget.gemspec", "find": "old", "replace": "new"}]}')
    allow(Reanimator::TextAgent).to receive_messages(any: agent, named: agent)
    allow(Reanimator::PullRequest).to receive(:new) { |*, **given| instance_double(Reanimator::PullRequest).tap { |request| allow(request).to receive(:open) { |**text| opened << given.merge(text) and "https://github.com/me/widget/pull/1" } } }
    said = StringIO.new
    allow(Reanimator::ActionsSurface).to receive(:print_report) { |text, **| said.puts(text) }
    look = Reanimator::FirstLook.new(repository, published: published)
    described_class.new(repository, talk: talk, look: look, changes: Reanimator::ProvenChanges.new(repository, directory: state)).run
    said.string
  end

  it "goes from a name to a pull request with two answers" do
    text = run(talk("", "y"))
    expect(text).to include("1. Bring it back", "Brought back. The suite passed 60 times", "Opened: https://github.com/me/widget/pull/1")
    expect(opened.first[:body]).to include("It moved.")
    expect(Dir.children(state).grep(/json/)).to eq([])
  end

  it "loses nothing on a no, and picks it up the next time without being told where it is" do
    expect(run(talk("1", "n"))).to include("Kept. Run reanimate me/widget again")
    expect(opened).to eq([])
    text = run(talk("y", "y"))
    expect(text).to include("Proving it once more", "Opened:").and satisfy { |said| !said.include?("Asking claude") }
    expect(opened.first[:body]).to include("It moved.")
  end

  it "shows all it would send before it asks, and sends nothing of a private project without a yes" do
    text = run(talk("1", "n"))
    expect(text).to match(/Asking claude, with your login.*^\+new$.*The pull request would say:.*It moved\..*Kept\./m)
    expect { run(talk("n", "1", "n"), secret: true) }.to raise_error(Reanimator::RepositoryError, /nothing was sent/)
    expect(run(talk("n", "1", "y", "y"), secret: true)).to include("Opened:")
    expect { run(Reanimator::Conversation.new(input: StringIO.new, output: StringIO.new, yes: true), secret: true) }.to raise_error(Reanimator::RepositoryError, /nothing was sent/)
  end

  it "shows the change when asked, and asks again" do
    expect(run(talk("1", "d", "n"))).to match(/^\+new.*Kept\./m)
  end

  it "starts over when a kept change no longer fits" do
    run(talk("1", "n"))
    File.write(File.join(project, "widget.gemspec"), "old\nmoved on\n")
    text = run(talk("y", "q"))
    expect(text).to include("does not hold any more")
    expect(opened).to eq([])
  end

  it "stops before the work where a change is still open, and where no one can answer" do
    expect(run(talk("1"), branches: ["bring-back"])).to include("still open there").and satisfy { |text| !text.include?("Finding out") }
    nobody = Reanimator::Conversation.new(input: StringIO.new, output: StringIO.new)
    expect(run(nobody)).to include("no one to ask").and satisfy { |text| !text.include?("Finding out") }
    expect(run(talk("q"))).not_to include("Finding out")
  end

  it "proposes nothing where the user cannot write, and nothing that is not steady" do
    expect(run(talk("1", "y"), permission: "READ")).to include("cannot write to me/widget", "kept in")
    stub_const("Reanimator::Mending::ROUNDS", 1)
    expect(run(talk("q", "1", "y"), steady: false)).not_to include("Opened")
    expect(opened).to eq([])
  end

  it "says that a project which works needs a release, when that is so" do
    published = Reanimator::PublishedPackage.new(registry: "RubyGems", version: "1", published_at: Time.utc(2020))
    expect(run(talk("1"), works: true, published: published)).to include("What it needs is a release: 1 change never reached")
    expect(run(talk("1"), works: true)).to include("nothing to bring back")
  end

  it "says which paths are not built, and takes the suggested answers when told to" do
    expect(run(talk("7"))).to include("\"Retire it properly\" is not built yet")
    expect(run(talk(yes: true))).to include("Opened:")
  end

  it "reads its few options, and refuses what it does not know" do
    expect(described_class.read(%w[me/widget --agent codex --yes])).to eq(["me/widget", {look: false, yes: true, agent: "codex"}])
    [%w[], %w[a/b c/d], %w[a/b --mend], %w[a/b --agent]].each { |arguments| expect { described_class.read(arguments) }.to raise_error(Reanimator::RepositoryError, /Usage/) }
  end

  describe Reanimator::Conversation do
    it "asks again for what is no answer, and takes the end of input for a no" do
      expect(talk("9", "x", "3").choose(%w[a b c], suggested: 0)).to eq(2)
      expect(talk("maybe", "y").agree?("ok?")).to be(true)
      expect(talk.agree?("ok?")).to be(false)
      expect(talk("").agree?("ok?")).to be(false)
      expect(talk.choose(%w[a], suggested: 0)).to be_nil
    end
  end
end
