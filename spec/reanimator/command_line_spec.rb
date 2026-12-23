# frozen_string_literal: true

RSpec.describe Reanimator::CommandLine do
  def separate(*given) = described_class.separate(given, valued: %w[format task_class])

  it "gives Thor the options, and every other word after --" do
    expect(separate("baseline", "a", "--execute", "b")).to eq(%w[baseline --execute -- a b])
    expect(separate("baseline", "a", "--format", "check", "--execute")).to eq(%w[baseline --format check --execute -- a])
    expect(separate("repair", "--task-class", "x", "--task_class", "y", "--task-class=z", "a")).to eq(%w[repair --task-class x --task_class y --task-class=z -- a])
    expect(separate("baseline", "--execute", "true", "-")).to eq(%w[baseline --execute -- true -])
    expect(separate("baseline", "--execute")).to eq(%w[baseline --execute])
    expect(separate("baseline", "--format", "--execute")).to eq(%w[baseline --format --execute])
    expect(separate("--version")).to eq(%w[--version])
    expect(separate).to eq([])
  end

  it "takes no word after -- for an option, whatever file has its name" do
    Dir.chdir(make_repo(files: {"--execute" => ""})) { expect(separate("portfolio", "a", "--", "--execute", "--")).to eq(%w[portfolio -- a --execute --]) }
  end

  it "refuses what it cannot tell" do
    [["--no-allow-unconfined=true", /both no and a value/], ["--skip_execute=T", /both no and a value/], ["--execute\n--x", /line break/]].each do |word, why|
      expect { separate("baseline", word) }.to raise_error(described_class::Unclear, why)
    end
    expect { separate("baseline", "--format", "x\n--allow-unconfined") }.to raise_error(described_class::Unclear, /line break/)
  end

  it "knows every option of the CLI that takes a value" do
    expect(Reanimator::CLI.valued_options).to contain_exactly("intent", "format", "name", "provider", "task_class", "since", "save", "snapshots", "family")
    kinds = Reanimator::CLI.all_commands.values.flat_map { |command| command.options.values }.group_by(&:name).transform_values { |options| options.map { |option| option.type == :boolean }.uniq }
    expect(kinds.values).to all(have_attributes(size: 1)) # one name never means both
  end
end
