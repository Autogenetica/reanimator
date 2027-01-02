# frozen_string_literal: true

require "net/http"

require "stringio"

RSpec.describe Reanimator::FirstLook do
  now = Time.utc(2026, 12, 30)

  def commit(date, name = "Ann", login = "ann") = {"committedDate" => date, "author" => {"name" => name, "user" => {"login" => login}}}

  def described(files: %w[widget.gemspec test], commits: [commit("2023-01-19T00:00:00Z")], checks: nil, workflows: %w[ci.yml], package: nil, **rest)
    {"nameWithOwner" => "me/widget", "description" => "Widgets", "isArchived" => false, "viewerPermission" => "READ",
     "licenseInfo" => {"spdxId" => "MIT"}, "issues" => {"totalCount" => 3}, "pullRequests" => {"totalCount" => 1, "nodes" => [{"createdAt" => "2023-03-16T00:00:00Z"}]},
     "defaultBranchRef" => {"name" => "main", "target" => {"statusCheckRollup" => checks && {"state" => checks}, "history" => {"nodes" => commits}}},
     "root" => {"entries" => files.map { |name| {"name" => name} }}, "workflows" => {"entries" => workflows.map { |name| {"name" => name} }},
     "package" => package && {"text" => package}}.merge(rest.transform_keys(&:to_s))
  end

  define_method(:look) { |alerts: nil, **data| described_class.new(Reanimator::GitHubRepository.new(described(**data), alerts: alerts), now: now) }
  define_method(:screen) { |**data| Reanimator::Reports::FirstLook.new(look(**data)).render }

  it "tells people from bots, which keep a dead project looking busy" do
    bots = [commit("2026-12-29T00:00:00Z", "dependabot[bot]", "dependabot"), commit("2026-12-28T00:00:00Z", "renovate[bot]", nil)]
    expect(look(commits: bots + [commit("2023-01-19T00:00:00Z")]).activity).to eq(:quiet)
    expect(look(commits: [commit("2026-12-01T00:00:00Z")]).activity).to eq(:active)
    expect(look(commits: bots).activity).to eq(:unknown)
    expect(look(isArchived: true).activity).to eq(:archived)
  end

  it "takes agents that commit under their own name for machines too" do
    agents = [commit("2026-12-29T00:00:00Z", "Claude", "claude"), commit("2026-12-28T00:00:00Z", "GitHub Actions Bot", nil)]
    expect(look(commits: agents + [commit("2023-01-19T00:00:00Z", "Claudette", "claudette")]).activity).to eq(:quiet)
  end

  describe "what its users can install" do
    let(:commits) { [commit("2026-07-07T00:00:00Z").merge("messageHeadline" => "Merge pull request #5"), commit("2026-07-05T00:00:00Z").merge("messageHeadline" => "Fix nine bugs"), commit("2020-01-01T00:00:00Z")] }
    ruby, rust, node = Reanimator::Ecosystem::ALL
    answers = {
      ruby => {"version" => "0.1.0", "version_created_at" => "2020-03-20T00:00:00Z", "homepage_uri" => "https://github.com/me/widget"},
      rust => {"crate" => {"max_version" => "0.1.0", "updated_at" => "2020-03-20T00:00:00Z", "repository" => "https://github.com/me/widget.git"}},
      node => {"dist-tags" => {"latest" => "0.1.0"}, "time" => {"0.1.0" => "2020-03-20T00:00:00Z"}, "repository" => {"url" => "git+https://github.com/me/widget.git"}}
    }
    same = ->(name) { name == "me/widget" }

    it "says how old it is, and that finished work never reached them" do
      answers.each do |ecosystem, answer|
        published = Reanimator::PublishedPackage.of(ecosystem, "widget", same: same, get: ->(_url) { answer })
        text = Reanimator::Reports::FirstLook.new(described_class.new(Reanimator::GitHubRepository.new(described(commits: commits)), published: published, now: now)).render
        expect(text).to include("0.1.0 on #{ecosystem.registry}, 6.8 years ago; 1 change since then NOT released")
      end
    end

    it "takes no package for the project's on its name alone, nor an odd answer for one" do
      strangers = [answers[ruby].merge("homepage_uri" => "https://github.com/else/widget"), answers[ruby].merge("homepage_uri" => "https://evil.example/?github.com/me/widget"),
        answers[ruby].merge("homepage_uri" => "https://github.com.evil.example/me/widget"), answers[ruby].merge("homepage_uri" => 5), answers[ruby].merge("homepage_uri" => nil), {}, [], nil, answers[ruby].merge("version_created_at" => "x")]
      strangers.each { |answer| expect(Reanimator::PublishedPackage.of(ruby, "widget", same: same, get: ->(_url) { answer })).to be_nil }
      expect(Reanimator::PublishedPackage.of(ruby, "../x?y", same: same, get: ->(_url) { raise "asked" })).to be_nil
    end

    it "reads the package's name from the manifest" do
      expect(ruby.package_name(%w[widget.gemspec lib])).to eq("widget")
      expect(ruby.package_name(%w[a.gemspec b.gemspec])).to be_nil
      expect(rust.package_name([], manifest: "[lib]\nname = \"no\"\n\n[package]\nedition = \"2018\"\nname = \"dog\"\n")).to eq("dog")
      expect(node.package_name([], manifest: '{"name": "@me/widget"}')).to eq("@me/widget")
      expect(node.package_name([], manifest: "no")).to be_nil
    end

    it "follows a repository that was moved" do
      gh = ->(_query, **variables) { (variables[:owner] == "old") ? {"nameWithOwner" => "me/widget"} : raise(Reanimator::RepositoryError, "gone") }
      expect(%w[me/widget old/widget other/widget].map { |name| Reanimator::GitHubRepository.same?(name, "me/widget", gh: gh) }).to eq([true, true, false])
    end
  end

  it "knows a project by its files, in each language, and finds the suite or says it cannot" do
    {
      {files: %w[widget.gemspec test]} => ["Ruby", true],
      {files: %w[Gemfile lib]} => ["Ruby", false],
      {files: %w[Cargo.toml src tests]} => ["Rust", true],
      {files: %w[Cargo.toml src]} => ["Rust", nil],
      {files: %w[package.json], package: '{"scripts": {"test": "jest"}}'} => ["TypeScript or JavaScript", true],
      {files: %w[package.json test], package: '{"scripts": {"test": "echo \"Error: no test specified\" && exit 1"}}'} => ["TypeScript or JavaScript", false],
      {files: %w[package.json], package: "[1]"} => ["TypeScript or JavaScript", nil],
      {files: %w[package.json], package: '{"scripts": "x"}'} => ["TypeScript or JavaScript", false],
      {files: %w[package.json], package: "not json"} => ["TypeScript or JavaScript", nil],
      {files: %w[main.zig tests]} => [nil, nil]
    }.each do |data, (name, suite)|
      expect([look(**data).ecosystems.first&.name, look(**data).suite?]).to eq([name, suite]), data.inspect
    end
  end

  it "says what stands in the way of a proven repair" do
    expect(look.obstacles).to eq([])
    expect(look(files: %w[Gemfile], licenseInfo: nil).obstacles).to match([/no tests were seen/, /no licence/])
  end

  it "claims nothing that it did not see" do
    expect(screen).to include("nothing was run", "holds no result", "3.9 years ago", "3 issues, 1 pull request").and satisfy { |text| !text.include?("security alert") }
    expect(screen(alerts: 44)).to include("44 security alerts")
    expect(screen(checks: "FAILURE")).to include("FAILING")
    expect(screen(checks: "PENDING")).to include("still running")
    expect(screen(workflows: [])).to match(/CI: +none seen/)
    expect(screen(workflows: [], checks: "SUCCESS")).to include("no GitHub workflow; passing at the newest commit, by another service")
    expect(screen(workflows: [], files: %w[Cargo.toml .travis.yml])).to include("no GitHub workflow; there is a .travis.yml")
    expect(screen(files: %w[Gemfile])).to match(/Tests: +none seen in its root folder/)
  end

  it "says that a registry was not asked, or did not answer, and asks none about a private project" do
    allow(Reanimator::PublishedPackage).to receive(:get).and_raise(Reanimator::PublishedPackage::Unreachable)
    render = ->(**about) { Reanimator::Reports::FirstLook.new(described_class.at(Reanimator::GitHubRepository.new(described(**about)))).render }
    expect(render[isPrivate: false]).to include("its registry could not be asked")
    expect(render[isPrivate: true]).to include("no registry was asked, as it is private")
    expect(Reanimator::PublishedPackage).to have_received(:get).once
  end

  it "takes a registry that hangs up, or answers with nonsense or too much, for one that did not answer" do
    [EOFError, Net::HTTPBadResponse, URI::InvalidURIError, SocketError].each do |error|
      allow(Net::HTTP).to receive(:start).and_raise(error)
      expect { Reanimator::PublishedPackage.get("https://example.com/x") }.to raise_error(Reanimator::PublishedPackage::Unreachable), error.name
    end
    stub_const("Reanimator::PublishedPackage::BYTES", 3)
    answer = Net::HTTPOK.new("1.1", "200", "OK").tap { |given| given.define_singleton_method(:read_body) { |&part| 3.times { part.call("xx") } } }
    expect { Reanimator::PublishedPackage.send(:bounded, answer) }.to raise_error(Reanimator::PublishedPackage::Unreachable, /too much/)
  end

  it "looks after a project in the language of its package or suite, not of a tool beside it" do
    jest = %({"scripts": {"test": "jest"}})
    {%w[Gemfile package.json] => :node, %w[Gemfile Rakefile package.json] => :ruby, %w[a.gemspec package.json] => :ruby, %w[Gemfile Cargo.toml src] => :rust, %w[Gemfile] => :ruby}
      .each { |files, key| expect(look(files: files, package: jest).ecosystem.key).to eq(key), files.inspect }
    expect(look(files: %w[Gemfile package.json], package: "{}").ecosystem.key).to eq(:ruby)
    expect(look(files: %w[Gemfile .gitmodules]).obstacles.join).to include("submodules, which are not fetched yet")
  end

  it "asks gh for plain answers, whatever the terminal is set to" do
    allow(Reanimator::GitHubRepository).to receive(:tool).and_return("gh")
    allow(Reanimator::Tool).to receive(:run).and_return(Reanimator::Tool::Result.new("\e[1m{", "", true, false))
    expect { Reanimator::GitHubRepository.find("me/widget") }.to raise_error(Reanimator::RepositoryError, /answer could not be read/)
    expect(Reanimator::Tool).to have_received(:run).with(any_args, hash_including(env: hash_including("CLICOLOR_FORCE" => nil, "GH_FORCE_TTY" => nil)))
  end

  it "says what it cannot tell, or cannot use" do
    expect(screen(files: %w[pyproject.toml tests])).to match(/Language: +not recognised.*Tests: +cannot tell/m)
    expect(screen(files: %w[package.json], package: %({"scripts": {}}))).to include("none seen in the scripts of its package.json")
    expect(screen(files: %w[package.json yarn.lock], package: %({"scripts": {"test": "jest"}}))).to include("installed with yarn, which Reanimator cannot use yet")
    expect(look(files: %w[package.json yarn.lock package-lock.json]).other_tool).to be_nil
    expect(look(files: %w[package.json]).other_tool).to be_nil
  end

  it "offers every path, and suggests one" do
    expect(screen.scan(/^  \d\. /).size).to eq(Reanimator::CarePath::ALL.size)
    expect(screen).to include("1. Bring it back to active development (suggested)")
    expect(screen(commits: [commit("2026-12-20T00:00:00Z")])).to include("(suggested)", "Help me maintain it (not built yet)")
  end

  it "lets no description forge a line" do
    expect(screen(description: "x\n  Works now: yes, proven\e[2J").lines.grep(/\A +Works now/).size).to eq(1)
  end

  describe Reanimator::GitHubRepository do
    it "takes a name or an address, and nothing else" do
      asked = []
      gh = ->(_query, **variables) { asked << variables.values.join("/") and described }
      ["me/widget", "https://github.com/me/widget", "https://github.com/me/widget.git"].each { |given| described_class.find(given, gh: gh) }
      expect(asked).to eq(["me/widget"] * 3)
      ["widget", "me/widget/issues", "https://example.com/me/widget", "-f/x", "me/wid get", ""].each do |given|
        expect { described_class.find(given, gh: gh) }.to raise_error(Reanimator::RepositoryError, /write owner\/repo/), given
      end
    end

    it "takes the bytes that were committed, whatever line ends, keywords or filters are asked for" do
      files = {".gitattributes" => "*.rb text eol=crlf\n*.id ident\n*.f filter=mine\n", "x.rb" => "a\nb\n", "y.id" => "$Id$\n", "q.f" => "data\n"}
      source = make_repo(files: files)
      ident = %w[-c user.name=a -c user.email=a@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null]
      system("git", "init", "--quiet", "--template=", source) && system("git", "-C", source, *ident, "add", "--all") && system("git", "-C", source, *ident, "commit", "--quiet", "--message", "x")
      settings = File.join(make_repo, "config").tap { |path| File.write(path, "[filter \"mine\"]\n\tsmudge = echo SMUDGED\n[core]\n\tautocrlf = true\n") }
      stub_const("Reanimator::GitHubRepository::QUIET", {"GIT_CONFIG_GLOBAL" => settings})
      copy = File.join(make_repo, "copy")
      system("git", "clone", "--quiet", "--template=", "--no-checkout", source, copy)
      head = `git -C #{source} rev-parse HEAD`.strip
      about = ->(oid) { described_class.new({"nameWithOwner" => "a/b", "defaultBranchRef" => {"target" => {"oid" => oid}}}) }
      about[head].unpack(copy)
      expect(files.keys.to_h { |name| [name, File.binread(File.join(copy, name))] }).to eq(files)
      expect { about["other"].unpack(copy) }.to raise_error(Reanimator::RepositoryError, /changed while/)
    end

    it "says so when GitHub answers in a shape it never gives" do
      answers = ["null", "[]", '"x"', "5", '{"data":"x"}', '{"errors":"boom"}', '{"errors":["boom"]}', '{"data":{"repository":[]}}', "", "<html>"]
      answers.each do |answer|
        allow(Reanimator::Tool).to receive(:run).and_return(Reanimator::Tool::Result.new(answer, "down", false, false))
        allow(described_class).to receive(:tool).and_return("gh")
        expect { described_class.find("me/widget") }.to raise_error(Reanimator::RepositoryError), answer
        expect { described_class.mutate("mutation") }.to raise_error(Reanimator::RepositoryError), answer unless answer.include?("repository")
      end
      expect(described_class.new(described(latestRelease: {"tagName" => "v1", "publishedAt" => nil})).release).to be_nil
    end

    it "leaves nothing in the clone that says who made it" do
      mine = make_repo(files: {"f" => "x"})
      ident = %w[-c user.name=Someone -c user.email=someone@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null]
      [%w[init --quiet --template=], %w[add f], [*ident, "commit", "--quiet", "--message", "x", "--author", "A <a@example.com>"]].each { |command| system("git", "-C", mine, *command) }
      tree = `git -C #{mine} write-tree`.strip
      head = IO.popen({"GIT_AUTHOR_NAME" => "P", "GIT_AUTHOR_EMAIL" => "p@example.com", "GIT_COMMITTER_NAME" => "P", "GIT_COMMITTER_EMAIL" => "p@example.com"}, ["git", "-C", mine, "commit-tree", tree, "-m", "x"], &:read).strip
      system("git", "-C", mine, *ident, "update-ref", "HEAD", head)
      settings = File.join(make_repo, "config").tap { |path| File.write(path, "[user]\n\tname = Secret Name\n\temail = secret@example.com\n[url \"file://#{mine}\"]\n\tinsteadOf = https://github.com/a/b.git\n[clone]\n\tdefaultRemoteName = secretremote\n") }
      stub_const("#{described_class}::QUIET", described_class::QUIET.merge("GIT_CONFIG_GLOBAL" => settings))
      stub_const("#{described_class}::PLAIN", described_class::PLAIN.map { |setting| setting.sub("file.allow=never", "file.allow=always") })
      copy = described_class.new({"nameWithOwner" => "a/b", "defaultBranchRef" => {"target" => {"oid" => head}}}).fetch(File.join(make_repo, "copy"))
      expect(File.read(File.join(copy, "f"))).to eq("x")
      expect(Dir.exist?(File.join(copy, ".git/logs"))).to be(false)
      held = Dir.glob("**/*", File::FNM_DOTMATCH, base: copy).map { |path| File.join(copy, path) }.select { |path| File.file?(path) }.map { |path| File.binread(path) }
      expect(held.grep(/secret/i)).to eq([])
    end

    it "refuses a tree that this disk cannot hold, where it would prove less than is there" do
      mine = make_repo
      git = ->(*command, **options) { system("git", "-C", mine, *command, **options) }
      git["init", "--quiet", "--template="]
      File.write(File.join(mine, "x"), "x")
      blob = `git -C #{mine} hash-object -w x`.strip
      heads = [%w[A_spec a_spec], ["e\u0301_spec", "\u00E9_spec"], %w[one two]].map do |names|
        git["read-tree", "--empty"]
        # Given as arguments, git on a Mac would write both accents one way.
        IO.popen(["git", "-C", mine, "update-index", "-z", "--index-info"], "w") { |io| names.each { |name| io.write("100644 #{blob}\t#{name}\0") } }
        tree = `git -C #{mine} write-tree`.strip
        `git -C #{mine} -c user.name=a -c user.email=a@example.com -c commit.gpgsign=false commit-tree #{tree} -m x`.strip
      end
      results = heads.map do |head|
        git["update-ref", "refs/heads/main", head] && git["symbolic-ref", "HEAD", "refs/heads/main"]
        copy = File.join(make_repo, "copy")
        system("git", "clone", "--quiet", "--template=", "--no-checkout", mine, copy)
        found = described_class.new({"nameWithOwner" => "a/b", "defaultBranchRef" => {"target" => {"oid" => head}}})
        begin
          Dir.children(found.unpack(copy)).size - 1
        rescue Reanimator::RepositoryError => e
          e.message[/cannot hold/]
        end
      end
      expect(results[0..1]).to all(eq("cannot hold").or(eq(2)))
      expect(results.last).to eq(2)
      folds = File.exist?(File.join(mine, ".GIT"))
      expect(results.first).to eq(folds ? "cannot hold" : 2)
    end

    it "touches no repository that the environment names" do
      mine = make_repo(files: {"f" => "one"})
      ident = %w[-c user.name=a -c user.email=a@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null]
      [%w[init --quiet --template=], %w[add f], [*ident, "commit", "--quiet", "--message", "x"]].each { |command| system("git", "-C", mine, *command) }
      copy = File.join(make_repo, "copy")
      system("git", "clone", "--quiet", "--template=", "--no-checkout", mine, copy)
      head = `git -C #{mine} rev-parse HEAD`.strip
      File.write(File.join(mine, "f"), "staged")
      system("git", "-C", mine, "add", "f")
      names = {"GIT_DIR" => File.join(mine, ".git"), "GIT_INDEX_FILE" => File.join(mine, ".git/index")}
      names.each { |name, place| ENV[name] = place }
      described_class.new({"nameWithOwner" => "a/b", "defaultBranchRef" => {"target" => {"oid" => head}}}).unpack(copy)
      names.each_key { |name| ENV.delete(name) }
      expect([`git -C #{mine} show :f`, File.read(File.join(copy, "f"))]).to eq(%w[staged one])
    ensure
      names&.each_key { |name| ENV.delete(name) }
    end

    it "asks for alerts only where they can be read, and does not take a refusal for none" do
      queries = []
      gh = lambda do |query, **|
        queries << query
        next described(viewerPermission: "ADMIN") unless query.include?("vulnerabilityAlerts")

        raise Reanimator::RepositoryError, "forbidden"
      end
      expect(described_class.find("me/widget", gh: gh).alerts).to be_nil
      expect(queries.size).to eq(2)
      expect(described_class.find("me/widget", gh: ->(query, **) { query.include?("vulnerabilityAlerts") ? raise("asked") : described }).alerts).to be_nil
    end
  end

  it "ends with one line and a status when it cannot go on" do
    said = nil
    allow(Reanimator::ActionsSurface).to receive(:print_report) { |text, out:| said = [text, out] }
    expect { Reanimator::Reanimate.start(["widget"]) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    expect(said).to match([/\Areanimate: "widget" is not a GitHub repository.*\z/, $stderr])
  end
end
