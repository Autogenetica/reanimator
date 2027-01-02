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

  let(:sent) { [] }

  # What a run says, with the containers, the agent and GitHub stood in for.
  # It ends in `outcome`.
  attr_reader :outcome

  def repository(permission: "ADMIN", branches: [], proposal: nil, secret: false, archived: false)
    data = {"id" => "R", "nameWithOwner" => "me/widget", "viewerPermission" => permission, "isPrivate" => secret, "isArchived" => archived, "licenseInfo" => {"spdxId" => "MIT"}, "issues" => {"totalCount" => 0},
            "pullRequests" => {"totalCount" => 0, "nodes" => []}, "refs" => {"nodes" => branches.map { |name| {"name" => name} }}, "proposals" => {"nodes" => [proposal].compact},
            "root" => {"entries" => [{"name" => "widget.gemspec"}, {"name" => "test"}]},
            "defaultBranchRef" => {"name" => "main", "target" => {"oid" => "abc", "history" => {"nodes" => [{"committedDate" => "2023-01-19T00:00:00Z", "messageHeadline" => "x", "author" => {"name" => "Ann"}}]}}}}
    from = project
    Reanimator::GitHubRepository.new(data).tap { |found| found.define_singleton_method(:fetch) { |into| into.tap { FileUtils.cp_r(from, into) } } }
  end

  def stand_in(works: false, steady: true, hiccup: false, github: nil, heals: false, counts: nil)
    tries = 0
    allow(Reanimator::Workbench).to receive(:new) do |place, **|
      bench = Object.new
      bench.define_singleton_method(:source) { place }
      bench.define_singleton_method(:attempt) do |name, repeat: false, **, &block|
        tries += 1
        block&.call(place)
        fixed = works || (heals && name == "as it is" && tries > 1) || (hiccup && tries > 1) || (File.read(File.join(place, "widget.gemspec")).include?("new") && (steady || !repeat))
        ran = counts&.fetch(fixed ? :with : :without)
        said = ran ? "#{ran} runs, 1 assertions" : "LoadError"
        Reanimator::Workbench::Attempt.new(name, fixed ? :passed : :test, said, repeat ? 60 : 1)
      end
      bench
    end
    asked = sent
    agent = instance_double(Reanimator::TextAgent::Claude, name: "claude")
    allow(agent).to receive(:ask) { |prompt| asked << prompt and '{"why": "It moved.", "edits": [{"path": "widget.gemspec", "find": "old", "replace": "new"}]}' }
    allow(Reanimator::TextAgent).to receive_messages(any: agent, named: agent)
    allow(Reanimator::PullRequest).to receive(:new) do |*, **given|
      instance_double(Reanimator::PullRequest).tap { |request| allow(request).to receive(:open) { |**text| github ? github.call : opened << given.merge(text) and "https://github.com/me/widget/pull/1" } }
    end
  end

  def run(talk, published: nil, works: false, steady: true, hiccup: false, github: nil, heals: false, counts: nil, **about)
    stand_in(works: works, steady: steady, hiccup: hiccup, github: github, heals: heals, counts: counts)
    said = StringIO.new
    allow(Reanimator::ActionsSurface).to receive(:print_report) { |text, **| said.puts(text) }
    found = repository(**about)
    look = Reanimator::FirstLook.new(found, published: published)
    @outcome = described_class.new(found, talk: talk, look: look, changes: Reanimator::ProvenChanges.new(found, directory: state)).run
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

  it "proposes nothing that the project does not need, whether the change is new or was kept" do
    expect(run(talk("1", "y"), heals: true)).to include("passes without the change too").and satisfy { |text| !text.include?("The pull request would say") }
    run(talk("1", "n"))
    expect(run(talk("y", "y"), works: true)).to include("passes without the change too")
    expect([opened, outcome, Dir.children(state).grep(/json/)]).to eq([[], :needs_more, []])
  end

  it "proposes no kept change that leaves out tests the project has gained since" do
    run(talk("1", "n"), counts: {with: 1, without: 1})
    text = run(talk("y", "y"), counts: {with: 1, without: 11})
    expect(text).to include("Where 11 tests ran without the change, only 1 did with it").and satisfy { |said| !said.include?("The pull request would say") }
    expect([opened, outcome, Dir.children(state).grep(/json/)]).to eq([[], :needs_more, []])
  end

  it "sends the agent at first what the question says, and nothing else" do
    {"test/test_helper.rb" => "HELPER", "app/helpers/billing_helper.rb" => "BILLING", "config/database.yml" => "DATABASE", "LoadError" => "NAMED"}.each do |path, text|
      FileUtils.mkdir_p(File.dirname(File.join(project, path))) && File.write(File.join(project, path), text)
    end
    expect(run(talk("1", "n"))).to include("It is sent, as text: the failure, the files that the failure names, the names of all its files, its manifests and test helpers, and any file it then asks for")
    expect(sent.first).to include("HELPER", "NAMED", "config/database.yml", "<<<FILE widget.gemspec").and satisfy { |text| !text.match?(/BILLING|DATABASE/) }
  end

  it "says that a kept change is gone when another run took it" do
    gone = talk("1", "n")
    allow(gone).to receive(:agree?) { FileUtils.rm_f(Dir.glob("#{state}/*")) && false }
    expect(run(gone)).to include("not kept any more").and satisfy { |text| !text.include?("Kept. Run") }
  end

  it "stops before the work where the project's tool is not known" do
    found = repository
    found.instance_variable_get(:@data)["root"] = {"entries" => [{"name" => "package.json"}, {"name" => "pnpm-lock.yaml"}]}
    talk = self.talk("1")
    allow(Reanimator::ActionsSurface).to receive(:print_report)
    expect { described_class.new(found, talk: talk, look: Reanimator::FirstLook.new(found), changes: Reanimator::ProvenChanges.new(found, directory: state)).run }.to raise_error(Reanimator::RepositoryError, /pnpm, which Reanimator cannot use/)
  end

  it "keeps a change whose next proof fails, as the network or an unlucky order can do that" do
    run(talk("1", "n"))
    text = run(talk("y", "q"), steady: false)
    expect(text).to include("did not pass this time", "It is kept").and satisfy { |said| !said.include?("dropped") }
    expect(Dir.children(state).grep(/json/).size).to eq(1)
  end

  it "says before the work that a lockfile marked as a program could not be proposed" do
    File.write(File.join(project, "Gemfile.lock"), "x")
    File.chmod(0o755, File.join(project, "Gemfile.lock"))
    expect { run(talk("1")) }.to raise_error(Reanimator::RepositoryError, /Gemfile.lock is marked as a program/)
  end

  it "stops before the work where a change is still open, and says what else a branch left there is" do
    left = ->(**proposal) { run(talk("1"), branches: ["bring-back"], proposal: proposal.transform_keys(&:to_s).then { |given| given unless given.empty? }) }
    expect(left[state: "OPEN", url: "U"]).to include("still open: U").and satisfy { |text| !text.include?("Finding out") }
    expect(left[state: "MERGED", url: "U"]).to include("its pull request was merged: U. Delete the branch")
    expect(left[]).to include("still there, without a pull request. Delete")
    expect(outcome).to eq(:needs_more)
  end

  it "stops before the work where nothing could come of it, or no one can answer" do
    expect(run(talk("1"), archived: true)).to include("It is archived").and satisfy { |text| !text.include?("Finding out") }
    File.chmod(0o500, state)
    expect { run(talk("1")) }.to raise_error(Reanimator::RepositoryError, /cannot be written/)
    File.chmod(0o700, state)
    nobody = Reanimator::Conversation.new(input: StringIO.new, output: StringIO.new)
    expect(run(nobody)).to include("no one to ask").and satisfy { |text| !text.include?("Finding out") }
    expect(run(talk("q"))).not_to include("Finding out")
  end

  it "proposes nothing where the user cannot write, and nothing that is not steady" do
    text = run(talk("1", "y"), permission: "READ")
    expect(text).to include("cannot write to me/widget", "git apply")
    copy = make_repo(files: {"widget.gemspec" => "old"})
    expect(system("git", "-C", copy, "apply", text[/git apply (\S+)/, 1])).to be(true)
    expect(File.read(File.join(copy, "widget.gemspec"))).to eq("new")
    expect(run(talk("y"), permission: "READ")).to include("+new", "Any file of a change can decide", "Without the change").and satisfy { |again| !again.include?("Asking claude") }
    stub_const("Reanimator::Mending::ROUNDS", 1)
    expect(run(talk("n", "1", "y"), steady: false)).not_to include("Opened")
    expect([opened, outcome]).to eq([[], :needs_more])
  end

  it "says that a project which works needs a release, when that is so" do
    published = Reanimator::PublishedPackage.new(registry: "RubyGems", version: "1", published_at: Time.utc(2020))
    expect(run(talk("1"), works: true, published: published)).to include("What it needs is a release: 1 change never reached")
    expect(run(talk("1"), works: true)).to include("nothing to bring back")
  end

  it "proposes no change that is none, and does not say that it brought anything back by it" do
    expect(run(talk("1", "y"), hiccup: true)).to include("passed with nothing changed").and satisfy { |text| !text.include?("The pull request would say") }
    expect(opened).to eq([])
  end

  it "asks no agent when Docker could not do its part, and keeps what was kept" do
    run(talk("1", "n"))
    failing = ->(*) { raise Reanimator::Workbench::Unavailable, "Docker could not run it" }
    sent.clear
    ["y", "n"].each do |answer|
      stand_in
      found = repository
      allow(Reanimator::Workbench).to receive(:new) { |*, **| Object.new.tap { |bench| bench.define_singleton_method(:attempt) { |*, **| failing.call } && bench.define_singleton_method(:source) { "" } } }
      expect { described_class.new(found, talk: talk(answer, "1"), look: Reanimator::FirstLook.new(found), changes: Reanimator::ProvenChanges.new(found, directory: state)).run }.to raise_error(Reanimator::Workbench::Unavailable)
    end
    expect([sent, Dir.children(state).grep(/json/).size]).to eq([[], 1])
  end

  it "says which paths are not built, and takes the suggested answers when told to" do
    expect(run(talk("q"))).to include("Retire it properly (not built yet)")
    expect(run(talk("7"))).to include("\"Retire it properly\" is not built yet")
    expect(run(talk(yes: true))).to include("Opened:")
  end

  it "reads its few options, and refuses what it does not know" do
    expect(described_class.read(%w[me/widget --agent codex --yes])).to eq(["me/widget", {look: false, yes: true, agent: "codex"}])
    [%w[], %w[a/b c/d], %w[a/b --mend], %w[a/b --agent]].each { |arguments| expect { described_class.read(arguments) }.to raise_error(Reanimator::RepositoryError, /Usage/) }
  end

  describe ".start" do
    def started(*arguments, input: nil, **about)
      stand_in(**about.slice(:works, :github))
      found = repository(**about.except(:works, :github))
      allow(Reanimator::GitHubRepository).to receive(:find).and_return(found)
      allow(Reanimator::FirstLook).to receive(:at).and_return(Reanimator::FirstLook.new(found))
      allow(Reanimator::ProvenChanges).to receive(:directory).and_return(state)
      allow(Reanimator::Conversation).to receive(:new).and_wrap_original { |original, **options| input ? talk(*input, **options) : original.call(input: StringIO.new, output: StringIO.new, **options) }
      out = StringIO.new
      allow(Reanimator::ActionsSurface).to receive(:print_report) { |text, **| out.puts(text) }
      status = begin
        described_class.start(["me/widget", *arguments])
        0
      rescue SystemExit => e
        e.status
      end
      [status, out.string]
    end

    it "only looks with --look, and goes all the way with --yes" do
      status, text = started("--look")
      expect([status, text.include?("What do you want"), text.include?("no one to ask")]).to eq([0, true, false])
      expect(Reanimator::Workbench).not_to have_received(:new)
      expect(started.first).to eq(2)
      status, text = started("--yes")
      expect([status, text]).to match([0, /Opened:/])
    end

    it "says where it stands when it is stopped, before, and while it proposes" do
      expect(started("--yes", github: -> { raise Interrupt })).to match([130, /Stopped\. It was being proposed: a branch named reanimate\/bring-back may be there.*The change is kept/])
      expect(started("--yes", github: -> { raise Reanimator::RepositoryError, "GitHub refused: x" })).to match([1, /refused: x\n.*may be there/])
      allow(Reanimator::Mending).to receive(:new).and_raise(Interrupt)
      FileUtils.rm_f(Dir.glob("#{state}/*"))
      allow(Reanimator::GitHubRepository).to receive(:find).and_raise(Interrupt)
      expect { described_class.start(["me/widget"]) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(130) }
    end
  end

  describe Reanimator::Conversation do
    it "takes no key that was pressed during the work for an answer" do
      require "pty"
      PTY.open do |theirs, ours|
        theirs.puts("y")
        sleep 0.1
        out = StringIO.new
        answer = Thread.new { described_class.new(input: ours, output: out).agree?("send it?") }
        sleep 0.1 until out.string.include?("send it?")
        theirs.puts("n")
        expect(answer.value).to be(false)
      end
    end

    it "asks again for what is no answer, and takes the end of input for a no" do
      expect(talk("9", "x", "3").choose(%w[a b c], suggested: 0)).to eq(2)
      expect(talk("maybe", "y").agree?("ok?")).to be(true)
      expect(talk.agree?("ok?")).to be(false)
      expect(talk("").agree?("ok?")).to be(false)
      expect(talk.choose(%w[a], suggested: 0)).to be_nil
      expect(talk("\xC3", "1").choose(%w[a], suggested: 0)).to eq(0)
    end
  end
end
