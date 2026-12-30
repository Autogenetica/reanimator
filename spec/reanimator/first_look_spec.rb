# frozen_string_literal: true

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

  it "knows a project by its files, in each language, and finds the suite or says it cannot" do
    {
      {files: %w[widget.gemspec test]} => ["Ruby", true],
      {files: %w[Gemfile lib]} => ["Ruby", false],
      {files: %w[Cargo.toml src tests]} => ["Rust", true],
      {files: %w[Cargo.toml src]} => ["Rust", nil],
      {files: %w[package.json], package: '{"scripts": {"test": "jest"}}'} => ["TypeScript or JavaScript", true],
      {files: %w[package.json test], package: '{"scripts": {"test": "echo \"Error: no test specified\" && exit 1"}}'} => ["TypeScript or JavaScript", false],
      {files: %w[package.json], package: "not json"} => ["TypeScript or JavaScript", nil],
      {files: %w[main.zig]} => [nil, false]
    }.each do |data, (name, suite)|
      expect([look(**data).ecosystems.first&.name, look(**data).suite?]).to eq([name, suite]), data.inspect
    end
  end

  it "says what stands in the way of a proven repair" do
    expect(look.obstacles).to eq([])
    expect(look(files: %w[Gemfile], licenseInfo: nil).obstacles).to match([/no tests/, /no licence/])
  end

  it "claims nothing that it did not see" do
    expect(screen).to include("nothing was run", "holds no result", "3.9 years ago", "3 issues, 1 pull request").and satisfy { |text| !text.include?("security alert") }
    expect(screen(alerts: 44)).to include("44 security alerts")
    expect(screen(checks: "FAILURE")).to include("FAILING")
    expect(screen(workflows: [])).to match(/CI: +none/)
  end

  it "offers every path, and to go on only where the user can write" do
    expect(screen.scan(/^  [> ] /).size).to eq(Reanimator::CarePath::ALL.size)
    expect(screen).to include("> Bring it back", "cannot write")
    expect(screen(viewerPermission: "ADMIN", commits: [commit("2026-12-20T00:00:00Z")])).to include("> Help me maintain it").and satisfy { |text| !text.include?("cannot write") }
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
    allow($stderr).to receive(:puts)
    expect { Reanimator::Reanimate.start(["widget"]) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    expect($stderr).to have_received(:puts).with(/\Areanimate: "widget" is not a GitHub repository/)
  end
end
