# frozen_string_literal: true

RSpec.describe Reanimator::CommandLine do
  def separate(*given) = described_class.separate(given, booleans: %w[execute record_all], valued: %w[format task_class])

  it "gives Thor each option with its value, and every other word after --" do
    expect(separate("baseline", "a", "--execute", "b")).to eq(%w[baseline --execute=true -- a b])
    expect(separate("baseline", "a", "--format", "check", "--execute")).to eq(%w[baseline --format=check --execute=true -- a])
    expect(separate("repair", "--task-class", "x", "--task_class", "y", "--task-class=z", "a")).to eq(%w[repair --task-class=x --task-class=y --task-class=z -- a])
    expect(separate("baseline", "--execute", "true", "T", "-")).to eq(%w[baseline --execute=true -- true T -])
    expect(separate("baseline", "--no-execute", "--skip_record_all", "true")).to eq(%w[baseline --execute=false --record-all=false -- true])
    expect(separate("baseline", "--record_all=true", "--execute=false")).to eq(%w[baseline --record-all=true --execute=false])
    expect(separate("--version")).to eq(%w[--version])
    expect(separate).to eq([])
  end

  it "takes no word after -- for an option, whatever file has its name" do
    Dir.chdir(make_repo(files: {"--execute" => ""})) { expect(separate("portfolio", "a", "--", "--execute", "--")).to eq(%w[portfolio -- a --execute --]) }
  end

  it "takes the permission before the command, and there alone" do
    expect(described_class.permission(["--allow-unconfined", "repair", "a"])).to eq([true, %w[repair a]])
    expect(described_class.permission(["--allow_unconfined"])).to eq([true, []])
    [[], ["repair", "--allow-unconfined"], ["--allow-unconfined=true", "repair"], ["--allow-unconfined\n", "repair"], ["x\n--allow-unconfined", "repair"]].each { |given| expect(described_class.permission(given)).to eq([false, given]) }
  end

  it "refuses what it cannot read, rather than leave it to Thor" do
    ["--no-record-all=true", "--skip_execute=T", "--execute=T", "--execute=", "--execute\n--x", "--execute=true\n", "--bogus", "--allow-unconfind", "-x", "--no-format=x", "---execute"].each do |word|
      expect { separate("baseline", word, "a") }.to raise_error(described_class::Unclear, /baseline cannot take .*see reanimator help baseline/m), word.inspect
    end
    [["--format"], ["--format", "--execute"], ["--format="], ["--format", "x\n--allow-unconfined"], ["--format=x\ny"], ["--format", "--", "a"]].each do |words|
      expect { separate("baseline", *words) }.to raise_error(described_class::Unclear, /needs a value/), words.inspect
    end
  end

  it "takes no whole name for an option, with a space or a slash in it either" do
    Dir.chdir(make_repo(files: {"--format=a b/x" => "", "--format=c/x" => ""})) do
      ["--format=a b", "--format=c/", "--format=c"].each { |word| expect { separate("baseline", word) }.to raise_error(described_class::Unclear, /named --format=/), word }
      expect(separate("baseline", "--format=d")).to eq(%w[baseline --format=d])
    end
  end

  it "refuses an option that is not text" do
    expect { separate("baseline", "--ex\xE9") }.to raise_error(described_class::Unclear, /not text/)
  end

  it "knows the options of each command, by any beginning of its name" do
    expect(Reanimator::CLI.options_by_kind("repair")).to eq([[], %w[provider task_class]])
    expect(Reanimator::CLI.options_by_kind("base")).to eq(Reanimator::CLI.options_by_kind("baseline"))
    expect(Reanimator::CLI.options_by_kind("inventory")).to eq([[], []])
  end

  it "knows every option of the CLI" do
    booleans, valued = Reanimator::CLI.options_by_kind("")
    expect(booleans).to contain_exactly("execute", "record", "export")
    expect(valued).to include("intent", "format", "name", "provider", "task_class", "since", "save", "snapshots", "family")
    expect(booleans & valued).to be_empty # one name never means both
  end
end
