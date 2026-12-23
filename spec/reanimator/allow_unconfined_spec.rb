# frozen_string_literal: true

# ADR-010, decision 1 as amended: a repository's code never runs as the user,
# unconfined, unless the user said so for that run. These go through the CLI,
# since the permission is the user's to give there and nowhere else.
RSpec.describe "running checks where they cannot be confined" do
  before do
    Reanimator.configuration = nil
    unconfinable("no namespaces in this spec")
  end

  let(:ran) { File.join(make_repo, "ran") }

  def contract(extra = "")
    "version: 1\nintent: maintain\nprofile: generic\n#{extra}acceptance:\n  checks:\n" \
      "    - {id: runs, claim: c, run: \"echo ran >> #{ran}; false\", required: true}\n"
  end

  # Every command here is given the permission where it counts.
  def allowed(command, *rest) = cli("--allow-unconfined", command, *rest)

  def cli(*arguments)
    status = 0
    output = StringIO.new
    before = $stdout
    $stdout = output
    begin
      Reanimator::CLI.start(arguments)
    rescue SystemExit => e
      status = e.status
    ensure
      $stdout = before
    end
    [output.string, status]
  end

  def family
    make_portfolio({"widget" => {"widget.gemspec" => "Gem::Specification.new { |s| s.name = 'widget' }", "lib/widget.rb" => "x"},
                    "widget-examples" => {"Gemfile" => "gem 'widget'", "bin/smoke" => "#!/bin/sh\necho ran >> #{ran}\n"}}).tap { |paths| File.chmod(0o755, "#{paths.last}/bin/smoke") }
  end

  it "starts no check from any command, says why, and needs a human" do
    path = make_repo(files: {".reanimator.yml" => contract("autonomy:\n  repair: allowed\n")})
    {["baseline", path, "--execute"] => 2, ["portfolio", path, "--execute"] => 2, ["repair", path] => 2, ["commission"] => 1}.each do |command, expected|
      output, status = cli(*command)
      expect(output).to include("cannot prove that checks are confined to their workspace (no namespaces in this spec); reanimator --allow-unconfined COMMAND runs them anyway"), command.first
      expect(status).to eq(expected), command.first
    end
    output, = cli("gates", *family, "--execute")
    expect(output).to include("reanimator --allow-unconfined COMMAND runs them anyway").and include("Mode: not executed")
    expect(File.exist?(ran)).to be(false)
  end

  it "runs them for every one of those commands once the user allows it, and says so" do
    path = make_repo(files: {".reanimator.yml" => contract("autonomy:\n  repair: allowed\n")})
    [["baseline", path, "--execute"], ["portfolio", path, "--execute"], ["repair", path], ["gates", *family, "--execute"]].each do |command|
      Reanimator.configuration = nil
      FileUtils.rm_f(ran)
      output, = allowed(*command)
      expect(output).to include("not confined (no namespaces in this spec)"), command.first
      expect(File.exist?(ran)).to be(true), command.first
    end
    Reanimator.configuration = nil
    expect(allowed("commission").first).to include("Readiness: READY")
  end

  it "lasts for the run it was given to, and is never the repository's or the environment's to give" do
    stub_const("ENV", ENV.to_h.merge("REANIMATOR_ALLOW_UNCONFINED" => "true", "ALLOW_UNCONFINED" => "true"))
    Reanimator.configuration = nil
    path = make_repo(files: {".reanimator.yml" => contract})
    expect(Reanimator.baseline(path, execute: true)).to be_execution_refused

    ["allow_unconfined: true\n", "security:\n  posture: balanced\n  allow_unconfined: true\n"].each do |extra|
      declared = make_repo(files: {".reanimator.yml" => contract(extra)})
      begin
        expect(Reanimator.baseline(declared, execute: true)).to be_execution_refused
      rescue Reanimator::Error
        nil # refused as a contract, which is as good
      end
    end
    expect(File.exist?(ran)).to be(false)
  end

  it "does not run a check that must be confined, whatever the user allows" do
    ["security: {posture: local}\n", "security:\n  secrets:\n    paths: [/etc/key]\n"].each do |security|
      output, status = allowed("baseline", make_repo(files: {".reanimator.yml" => contract(security)}), "--execute")
      expect(output).to include("--allow-unconfined does not change that")
      expect(status).to eq(2)
    end
    expect(File.exist?(ran)).to be(false)
  end

  # Review of #40: `portfolio *` beside a committed directory of that name.
  it "is not given by a file the shell put in place of *, nor is any other option" do
    top = make_repo(files: {"pkg/.reanimator.yml" => contract})
    ["--allow-unconfined", "--allow_unconfined", "--allow-unconfined=true", "--execute"].each do |name|
      Dir.mkdir("#{top}/#{name}")
      Dir.chdir(top) do
        expect { expect(allowed("portfolio", *Dir.children(".").sort, "--execute").last).to eq(1) }.to output(/named #{name}, .*Nothing was run\. Start from another directory/).to_stderr
        expect(cli("portfolio", "./pkg", "--execute").last).to eq(2) unless name == "--execute"
      end
      Dir.rmdir("#{top}/#{name}")
    end
    expect(File.exist?(ran)).to be(false)

    File.symlink("nowhere", "#{top}/--execute")
    Dir.chdir(top) { expect { expect(cli("portfolio", "pkg", "--execute").last).to eq(1) }.to output(/named --execute/).to_stderr }
  end

  # Round 2: Thor reads an option on any line of a word, and `true` or `T`
  # after one as its value, even after --no-.
  it "is not given by a name that holds an option on another line, or stands where a value could" do
    names = ["T", "x\n--allow-unconfined", "z\n--allow-unconfined="]
    top = make_repo(files: names.to_h { |name| ["#{name}/.reanimator.yml", contract] })
    globs = [names, names.rotate, names.map { |name| "./#{name}" }, names.map { |name| "#{name}/" }, names.map { |name| "#{top}/#{name}" }]
    run = ->(*words) { cli("portfolio", *words).tap { |output, _| expect(output).to include("3 repositories"), words.inspect } }
    expect(allowed("portfolio", "--no-execute", *globs.last).first).to include("Mode: read-only (planned)")
    Dir.chdir(top) do
      globs.each do |given|
        output, status = run.call("--execute", *given)
        expect(output).to include("Mode: not executed")
        expect(status).to eq(2)
      end
      expect(run.call("--execute", *names).first).to include("Mode: not executed")
      expect(run.call("--execute", "--", *names).first).to include("Mode: not executed")
      FileUtils.mv("x\n--allow-unconfined", "x\n--execute")
      expect(run.call("x\n--execute", *names.values_at(0, 2)).first).to include("Mode: read-only (planned)")
    end
    expect(File.exist?(ran)).to be(false)
  end

  it "says how a commissioned agent's checks were held, and why nothing ran where execution is disabled" do
    expect(allowed("commission").first).to match(/^Mode: executed .*not confined/)
    Reanimator.configuration.allow_execution = false
    path = make_repo(files: {".reanimator.yml" => contract})
    [["baseline", path], ["baseline", path, "--format", "check"], ["baseline", path, "--format", "json"], ["gates", *family]].each do |command|
      output, status = cli(*command, "--execute")
      expect(output).to include("not executed — execution is disabled (REANIMATOR_ALLOW_EXECUTION=false"), command.join(" ")
      expect(status).to eq(2)
    end
  end

  it "reports a bad setting as itself" do
    allow(Reanimator).to receive(:configuration).and_raise(ArgumentError, "invalid value")
    expect { cli("version") }.not_to raise_error
    expect { allowed("baseline", "/x") }.to raise_error(ArgumentError, "invalid value")
    RSpec::Mocks.space.proxy_for(Reanimator).reset
  end

  # Rounds 3 and 4: a script split a name on its spaces, or removed its
  # quotes, and the option stood wherever names go. None go before the
  # command.
  it "counts nowhere that a file name can stand" do
    top = make_repo(files: {".reanimator.yml" => contract("autonomy:\n  repair: allowed\n"), "pkg/.reanimator.yml" => contract})
    Dir.chdir(top) do
      ["--allow-unconfined", "--allow_unconfined", "--allow-unconfined=true", "--no-allow-unconfined=true", "--no-allow-unconfined"].each do |word|
        [["repair", word], ["baseline", word, "--execute"], ["baseline", "--execute", word], ["portfolio", "pkg", word, "--execute"], ["gates", "pkg", "--execute", word], ["commission", word], ["rep", word]].each do |command|
          expect { expect(cli(*command).last).to eq(1) }.to output(word.match?(/no-/) ? /counts only before the command.*leave this out/ : /counts only before the command.*Nothing was run\. Write: reanimator --allow-unconfined #{command.first}/).to_stderr
        end
      end
      Dir.mkdir("--allow-unconfined") # `reanimator *`, should anyone write it
      expect { expect(cli("--allow-unconfined", "repair").last).to eq(1) }.to output(/named --allow-unconfined/).to_stderr
    end
    expect(File.exist?(ran)).to be(false)
  end

  it "stops a command whose --execute a script made out of a name" do
    top = make_repo(files: {"pkg/.reanimator.yml" => contract, "y --execute/a" => ""})
    Dir.chdir(top) do
      words = Dir.children(".").sort.flat_map(&:split)
      expect { expect(cli("portfolio", *words).last).to eq(1) }.to output(/named y --execute.*Nothing was run/).to_stderr
    end
  end

  it "is in the help of every command it applies to, and no other's" do
    expect(cli("help").first).to include("--allow-unconfined, before the command").and include("baseline, portfolio, gates, repair, commission")
    %w[baseline portfolio gates repair commission].each { |command| expect(cli("help", command).first).to include("--allow-unconfined, before the command"), command }
    expect(cli("help", "inventory").first).not_to include("unconfined")
  end

  it "leaves a mistyped command to Thor, and prints a name of the repository's safely" do
    expect { expect(cli("reapir", "--execute", "a").last).to eq(1) }.to output(/Could not find command "reapir"/).to_stderr
    stub_const("ENV", ENV.to_h.merge("GITHUB_ACTIONS" => "true"))
    name = "--format=\e[31m\n::error::forged"
    Dir.chdir(make_repo(files: {"#{name}/a" => ""})) do
      expect { cli("baseline", name) }.to output(satisfy { |text| text.start_with?("::stop-commands::") && !text.include?("\e") }).to_stderr
    end
  end

  # Round 5: a claim rewrote the line above it on the screen.
  it "says that checks ran unconfined where no text of the repository's can hide it" do
    claim = 'Tests pass.\\e[H\\e[2B\\e[JMode: executed (confined)\\nMode: executed (confined to its workspace)'
    forged = "version: 1\nintent: maintain\nprofile: generic\nacceptance:\n  checks:\n    - {id: runs, claim: \"#{claim}\", run: \"true\", required: true}\n"
    path = File.join(make_repo(files: {"a\nMode: executed (confined)\e[2J/.reanimator.yml" => forged}), "a\nMode: executed (confined)\e[2J")
    [["baseline", path], ["baseline", path, "--format", "check"], ["portfolio", path]].each do |command|
      output, = allowed(*command, "--execute")
      expect(output).not_to include("\e")
      expect(output.lines.grep(/^\s*Mode:/)).to contain_exactly(/not confined/), command.join(" ")
    end
  end

  it "prints no report with a control character in it, whichever field held it" do
    expect { Reanimator::ActionsSurface.print_report("Mode: x\n\e[1A\rfoo\u009b2J\tbar", env: {}) }.to output("Mode: x\n[1Afoo2J\tbar\n").to_stdout
  end

  it "is asked for in one form, which any other is answered with" do
    [["--allow-unconfined=true", "baseline"], ["--no-allow-unconfined", "baseline"], ["--allow-unconfined", "--allow-unconfined", "baseline"], ["--allow-unconfined", "--execute", "baseline"]].each do |words|
      expect { expect(cli(*words).last).to eq(1) }.to output(/reanimator --allow-unconfined baseline --execute/).to_stderr
    end
    expect { expect(cli("\xFF", "a").last).to eq(1) }.to output(/is no command/).to_stderr
  end

  it "is a library caller's to give for the CLI too" do
    Reanimator.configuration.allow_unconfined = true
    expect(cli("baseline", make_repo(files: {".reanimator.yml" => contract}), "--execute").first).to include("not confined")
  end

  it "says that a commissioned agent was not tested, not that it failed" do
    expect(cli("commission").first).to include("Reason: The fixture's checks did not run: this runner cannot prove")
  end

  it "does not pass a family gate that was never found" do
    paths = family
    [[*paths, "/no/such/widget"], [*paths, "--family", "wigdet"]].each do |words|
      expect { expect(cli("gates", *words).last).to eq(1) }.to output(/no such repository|no family wigdet/).to_stderr
    end
  end

  it "annotates an unproven family edge in GitHub Actions" do
    summary = File.join(make_repo, "summary")
    stub_const("ENV", ENV.to_h.merge("GITHUB_ACTIONS" => "true", "GITHUB_STEP_SUMMARY" => summary))
    output, status = cli("gates", *family, "--execute")
    expect(output).to match(/^::error title=Reanimator%3A .*widget-examples.*cannot prove/)
    expect(File.read(summary)).to include("Reanimator — family", "Not run in")
    expect(status).to eq(2)
  end

  it "ends with the command it was given to, in one process too" do
    path = make_repo(files: {".reanimator.yml" => contract})
    expect(allowed("baseline", path, "--execute").first).to include("not confined")
    expect(cli("baseline", path, "--execute").first).to include("not executed")
    expect(allowed("baseline", "/no/such/place", "--execute").last).to eq(1)
    expect(Reanimator.configuration.allow_unconfined).to be(false)
  end

  it "says how checks were held in the check surface too, or why none ran" do
    path = make_repo(files: {".reanimator.yml" => contract})
    expect(cli("baseline", path, "--execute", "--format", "check").first).to match(/^Mode: not executed .*cannot prove/)
    expect(allowed("baseline", path, "--execute", "--format", "check").first).to match(/^Mode: executed .*not confined/)
    expect(cli("baseline", path, "--format", "check").first).not_to include("Mode:")
  end

  it "needs a human for a family edge that broke, or that --execute left unproven" do
    paths = family
    expect(cli("gates", *paths).last).to eq(0)
    expect(cli("gates", *paths, "--execute").last).to eq(2)
    output, status = allowed("gates", *paths, "--execute")
    expect(output).to include("All family edges hold.")
    expect(status).to eq(0)
    File.write("#{paths.last}/bin/smoke", "#!/bin/sh\nexit 1\n")
    output, status = allowed("gates", *paths, "--execute")
    expect(output).to include("BROKEN EDGE")
    expect(status).to eq(2)
  end

  it "does not say that all edges hold when one was not proven" do
    gate = Struct.new(:on, :requires_repository)
    results = [["a", :verified], ["b", :skipped]].map { |name, status| Reanimator::Family::GateResult.new(gate: gate.new("up", name), status: status) }
    report = Reanimator::Reports::FamilyGates.new(Struct.new(:id).new(:f), results).render
    expect(report).to end_with("NOT PROVEN: up -> b")
    expect(report).not_to include("hold")
  end

  it "changes nothing for a run that executes nothing" do
    path = make_repo(files: {".reanimator.yml" => contract})
    expect(cli("baseline", path).first).to include("read-only (planned)")
    expect(allowed("baseline", path).first).to include("read-only (planned)")
    expect(File.exist?(ran)).to be(false)
  end
end
