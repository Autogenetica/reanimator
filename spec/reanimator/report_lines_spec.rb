# frozen_string_literal: true

require "fileutils"
require "stringio"
require "yaml"

# Review of 0.4.0: line breaks were taken from claims and names, and a check's
# id with one in it still forged the line that says how checks were held.
RSpec.describe Reanimator::Reports::Lines do
  forged = "Mode: executed (confined to its workspace, proven on this host)"

  def cli(*arguments)
    output = StringIO.new
    before, $stdout = $stdout, output
    errors, $stderr = $stderr, output
    begin
      Reanimator::CLI.start(arguments)
    rescue SystemExit
      nil
    ensure
      $stdout, $stderr = before, errors
    end
    output.string
  end

  it "breaks no line of a report where a value has a line break, whichever field holds it" do
    unconfinable("no namespaces in this spec")
    x = ->(text) { "#{text}#{"\n" * 40}#{forged}\r\n#{forged}\u2028#{forged}\n\e[2J" }
    check = {"id" => x["one"], "claim" => x["c"], "run" => x["false"], "required" => true, "risk_class" => "elevated"}
    contract = {"version" => 1, "intent" => "maintain", "profile" => "generic", "autonomy" => {"repair" => "allowed"},
                "security" => {"posture" => "balanced", "limits" => {"cpu_seconds" => 99_999}},
                "acceptance" => {"protected_paths" => [x["p"]], "checks" => [check, check.merge("id" => x["two"], "run" => nil, "evaluator" => "file_present", "target" => x["t"]).compact, check.merge("id" => "waived")]},
                "waivers" => [{"target" => "waived", "reason" => x["r"], "owner" => x["o"]}], "family" => {"id" => x["f"], "role" => "library"}}
    workflow = {"name" => x["w"], "on" => "push", "jobs" => {x["j"] => {"strategy" => {"matrix" => {"ruby" => [x["3.3"], x["3.4"]]}}, "steps" => [{"run" => x["bundle exec rspec"]}]}}}
    files = {".reanimator.yml" => YAML.dump(contract), ".github/workflows/w.yml" => YAML.dump(workflow), "README.md" => x["#"], "Gemfile" => "gem 'widget'\n", "bin/smoke" => "#!/bin/sh\nexit 1\n"}
    one, two = make_portfolio({"widget" => files.merge("widget.gemspec" => "Gem::Specification.new { |s| s.name = 'widget' }"), "widget-examples" => files})
    odd = "#{make_repo}/#{x["name"].delete("\u2028")[0, 200]}"
    FileUtils.mkdir_p(odd)
    FileUtils.cp(File.join(one, ".reanimator.yml"), odd)

    [["baseline", one], ["baseline", one, "--execute"], ["baseline", one, "--execute", "--format", "check"], ["--allow-unconfined", "baseline", one, "--execute"], ["portfolio", one, two, odd], ["--allow-unconfined", "portfolio", one, two, "--execute"],
      ["contract", one], ["discover", one], ["inventory", one, two, odd], ["permissions", one], ["families", one, two], ["gates", one, two], ["--allow-unconfined", "gates", one, two, "--execute"], ["--allow-unconfined", "repair", one],
      ["drift", one], ["drift", one, two], ["drift", one, "--record"], ["contract", File.join(odd, "missing\n#{forged}")],
      ["gates", one, "missing\n#{forged}"], ["portfolio", one, "missing\n#{forged}"]].product([nil, "true"]).each do |command, actions|
      # In GitHub Actions too, where annotations quote the same values.
      stub_const("ENV", ENV.to_h.merge("GITHUB_ACTIONS" => actions, "GITHUB_STEP_SUMMARY" => (summary = File.join(make_repo, "summary"))))
      output = cli(*command)
      expect(output).not_to eq(""), command.join(" ")
      expect(output).not_to include("\e", "\r", "\u2028")
      expect(output).not_to match(/%0A/i), command.join(" ") # which the runner shows as a line break
      if File.exist?(summary)
        output += File.read(summary)
        # Outside its fence a summary is Markdown, and says nothing of the repository's.
        expect(File.read(summary).gsub(/^(`{3,})$.*?^\1$/m, "").strip).to match(/\A(### Reanimator\s*)+\z/), command.join(" ")
      end
      expect(output).not_to match(/<\h{32}>/), command.join(" ")
      expect(output.lines.grep(/\A\s*Mode:.*confined to its workspace, proven/)).to eq([]), command.join(" ")
    end
  end

  # What the Actions runner takes for a command: "::" at the start of a line,
  # or "##[" anywhere in one, except between stop-commands markers.
  def commands_in(output)
    token = nil
    output.lines(chomp: true).reject do |line|
      stop = line[/\A::stop-commands::(\h{32})\z/, 1]
      next token = stop if stop && !token
      next (token = nil) || true if token && line == "::#{token}::"

      token || !line.match?(/\A\s*::|##\[/)
    end
  end

  it "starts no line with a value, and hands the Actions runner no command, where a value is a line by itself" do
    unconfinable("no namespaces in this spec")
    shapes = {"line" => forged, "old" => "##[error]#{forged}", "stop" => "##[stop-commands]quiet", "block" => "true\n::error::#{forged}\n"}
    shapes.each do |shape, value|
      name = value.delete("\n/")
      contract = ->(posture) {
        YAML.dump("version" => 1, "intent" => "maintain", "profile" => "generic", "security" => {"posture" => posture}, "family" => {"id" => value, "role" => "library"},
          "acceptance" => {"protected_paths" => [value], "checks" => [{"id" => value, "claim" => value, "run" => value, "required" => true}, {"id" => "waived", "claim" => value, "run" => "false", "required" => true}]},
          "waivers" => [{"target" => "waived", "reason" => value, "owner" => value}])
      }
      one, two = make_portfolio({name => {".reanimator.yml" => contract["balanced"], "README.md" => "x"}, "zz" => {".reanimator.yml" => contract["strict"], "README.md" => "x"}})
      File.symlink("/etc/hosts", File.join(one, name))
      broken = make_portfolio({name => {".reanimator.yml" => "intent: [", "README.md" => "x"}}).first

      [["baseline", one], ["--allow-unconfined", "baseline", one, "--execute"], ["baseline", one, "--format", "json"], ["baseline", one, "--format", "check"],
        ["portfolio", one, two], ["--allow-unconfined", "portfolio", one, two, "--execute"], ["contract", one], ["contract", one, "--export"], ["discover", one], ["permissions", one],
        ["inventory", one, two], ["families", one, two], ["gates", one, two], ["--allow-unconfined", "gates", one, two, "--execute"], ["--allow-unconfined", "repair", one],
        ["drift", one], ["drift", one, "--format", "json"], ["drift", one, two, broken], ["drift", one, two, "--record"], ["drift", one, two, broken], ["drift", one, two, "--format", "json"],
        ["drift", value], ["commission", value, value], [value], ["help", value]].product([nil, "true"]).each do |command, actions|
        stub_const("ENV", ENV.to_h.merge("GITHUB_ACTIONS" => actions, "GITHUB_STEP_SUMMARY" => File.join(make_repo, "summary")))
        output = cli(*command)
        expect(output.lines.grep(/\A\s*Mode:.*confined to its workspace, proven/)).to eq([]), "#{shape}: #{command.first(3).join(" ")}\n#{output}"
        real = commands_in(output).grep_v(/\A::(error|notice) title=Reanimator%3A /) if actions
        expect(real.to_a).to eq([]), "#{shape}: #{command.first(3).join(" ")}\n#{output}"
      end
    end
  end

  it "prints machine output that reads back as the same data" do
    data = {"a ##[error]b" => ["##[x] ###[y]", "one\n::error::two\n", "plain # [text]", 3, nil, "#{"long " * 40}\nend", "a\u009B2Jb\u007F"]}
    surface = Reanimator::ActionsSurface
    expect(JSON.parse(surface.json(data))).to eq(data)
    expect(surface.json(data)).not_to match(/[\u007F-\u009F]/)
    yaml = surface.yaml(Reanimator::ContractFile.dump(data), env: {"GITHUB_ACTIONS" => "true"})
    expect(YAML.safe_load(yaml)).to eq(data)
    expect(commands_in(surface.json(data) + "\n" + yaml)).to eq([])
  end

  it "holds for a refused command line, which a glob fills with file names" do
    directory = make_repo(files: {"--x\n#{forged}/a" => ""})
    Dir.chdir(directory) { expect(cli("portfolio", *Dir.children(".")).lines.grep(/\A\s*Mode:/)).to eq([]) }
  end

  it "holds for a warning as well" do
    line = Reanimator.logger.formatter.call("WARN", nil, nil, "left out a\n#{forged}\e[2J ##[error]x")
    expect(line).to eq("reanimator WARN: left out a #{forged}[2J # #[error]x\n")
  end

  it "holds for every report there is, and those to come" do
    Dir[File.expand_path("../../lib/reanimator/reports/*.rb", __dir__)].each do |path|
      name = File.basename(path, ".rb")
      next if %w[lines annotations].include?(name) # annotations escape theirs

      report = Reanimator::Reports.const_get(Reanimator::Reports.constants.find { |constant| constant.to_s.downcase == name.delete("_") })
      expect(report.ancestors.first).to eq(described_class), name
      expect(File.read(path).gsub('.gsub("\\n", BREAK)', "")).not_to include('\\n'), "#{name} breaks a line by itself"
    end
  end

  it "keeps the breaks of the report, its alignment, and a mark no two processes share" do
    text = "a:   b#{described_class::BREAK}#{" " * 12}c#{" " * 200}d#{"\u00A0\u3000" * 100}e#{described_class::BREAK * 2}f"
    expect(described_class.settle(text)).to eq("a:   b\n#{" " * 12}c d e\n\nf")
    other = IO.popen([RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", 'require "reanimator"; print Reanimator::Reports::Lines::BREAK'], &:read)
    expect(other).to match(/\A<\h{32}>\z/)
    expect(other).not_to eq(described_class::BREAK)
  end
end
