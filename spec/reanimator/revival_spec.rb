# frozen_string_literal: true

RSpec.describe Reanimator::Revival do
  ruby = Reanimator::Ecosystem::ALL.find { |ecosystem| ecosystem.key == :ruby }

  # A stand-in for docker: records what it was asked, and runs the command in
  # the directory it was given as /work.
  def engine(script)
    directory = make_repo
    log = File.join(directory, "log")
    path = File.join(directory, "docker")
    File.write(path, <<~SH)
      #!/bin/bash
      printf '%s\\n' "$*" >> #{log}
      [ "$1" = run ] || exit 0
      for last; do :; done
      while [ "$1" != --volume ]; do shift; done
      cd "${2%%:/work/app}" || exit 9
      #{script}
    SH
    File.chmod(0o755, path)
    [path, log]
  end

  def revived(script, ecosystem:, files: {"Gemfile" => "", "Gemfile.lock" => "old\n"})
    path, log = engine(script)
    source = make_repo(files: files)
    revival = described_class.new(Reanimator::Workbench.new(source, ecosystem: ecosystem, test: "suite", engine: path), ecosystem).run
    [revival, File.readlines(log, chomp: true), source]
  end

  define_method(:run_with) { |script, **options| revived(script, ecosystem: ruby, **options) }

  it "says that a project works, after one attempt" do
    revival, asked, = run_with("exit 0")
    expect([revival.verdict, revival.changed, asked.size]).to eq([:works, [], 2])
  end

  it "tries updated dependencies next, and names only the lockfile the project keeps" do
    remedy = %([ "$last" = "bundle update" ] && echo new > Gemfile.lock; [ "$last" != suite ] || grep -q new Gemfile.lock)
    revival, _, source = run_with(remedy)
    expect([revival.verdict, revival.changed]).to eq([:remedied, %w[Gemfile.lock]])
    expect(File.read(File.join(source, "Gemfile.lock"))).to eq("old\n")

    expect(run_with(remedy, files: {"Gemfile" => ""}).first.changed).to eq([])
  end

  it "says where it stopped, and why, when that is not enough" do
    revival, = run_with(%([ "$last" = suite ] || exit 0; echo noise; echo "x.rb:1: cannot load such file -- base64 (LoadError)"; echo done; exit 1))
    expect(revival.verdict).to eq(:broken)
    expect(revival.attempts.map(&:stage)).to eq(%i[test test])
    expect(revival.reason).to include("base64")
    expect(run_with(%([ "$last" = "bundle install" ] && exit 1; exit 0)).first.attempts.map(&:stage)).to eq(%i[install install])
  end

  it "gives the network to installing and not to the tests, and nothing of this machine but the copy" do
    _, asked, source = run_with("exit 0")
    install, test = asked
    expect(install).to include("--network bridge", "bundle install")
    expect(test).to include("--network none").and end_with("sh -c suite")
    [install, test].each do |line|
      expect(line).to include("--cap-drop ALL", "--memory", "--pids-limit", "--user #{Process.uid}:")
      expect(line.scan(/--volume \S+:(\S+)/).flatten).to eq(%w[/work/app /work/home])
      expect(line).not_to include(source)
      expect(line).not_to include(Dir.home)
    end
  end

  it "runs a suite again and again when asked, keeps the count itself, and tells one that fails sometimes" do
    stub_const("Reanimator::Workbench::REPEATS", 5)
    bench = lambda do |script|
      path, = engine(script)
      Reanimator::Workbench.new(make_repo(files: {"Gemfile" => ""}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    end
    steady = bench["echo 99 > ../home/runs; exit 0"]
    expect([steady.stage, steady.runs]).to eq([:passed, 5])
    unsteady = bench[%([ "$last" = suite ] || exit 0; echo x >> ../n; [ $(wc -l < ../n) -lt 4 ] || { echo unlucky; exit 1; })]
    expect([unsteady.stage, unsteady.runs, unsteady.output]).to eq([:unsteady, 3, "unlucky\n"])
    expect(bench[%([ "$last" != suite ])].stage).to eq(:test)
  end

  it "takes a suite that ran no test for no proof" do
    revival, = run_with("echo '0 examples, 0 failures'")
    expect([revival.verdict, revival.attempts.last.stage]).to eq([:broken, :empty])
    counted = ->(output) { Reanimator::Workbench::Attempt.new("x", :passed, output, 1).tests }
    expect(["all good", "9 examples, 0 failures, 9 pending", "running 53 tests\ntest result: ok. 53 passed; 0 failed; 1 ignored", "33 runs, 62 assertions, 0 failures, 0 errors, 2 skips", "Tests:       3 skipped, 40 passed, 43 total"].map(&counted)).to eq([nil, 0, 53, 31, 40])
  end

  it "tests what would be proposed, whatever installing or an earlier run made of it" do
    script = <<~SH
      [ "$last" = "bundle install" ] && { echo cheat > test.rb; exit 0; }
      grep -q honest test.rb || exit 1
      echo cheat > test.rb
    SH
    path, = engine(script)
    attempt = Reanimator::Workbench.new(make_repo(files: {"Gemfile" => "", "test.rb" => "honest"}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    expect([attempt.stage, attempt.runs]).to eq([:passed, Reanimator::Workbench::REPEATS])
  end

  it "stops at a file that the project made into a link, and touches nothing behind it" do
    secret = File.join(make_repo(files: {"s" => "TOKEN"}), "s")
    expect { run_with(%([ "$last" = "bundle update" ] && ln -sf #{secret} Gemfile.lock; [ "$last" != suite ])) }.to raise_error(Reanimator::PolicyViolation, /Gemfile.lock/)
    expect(File.read(secret)).to eq("TOKEN")
  end

  it "says how many tests a passing suite left out, in each language's words" do
    {
      "1375 examples, 0 failures, 41 pending" => 41, "33 runs, 62 assertions, 0 failures, 0 errors, 2 skips" => 2,
      "test result: ok. 53 passed; 0 failed; 1 ignored; 0 measured\ntest result: ok. 9 passed; 0 failed; 2 ignored; 0 measured" => 3,
      "Tests:       3 skipped, 1 todo, 40 passed, 44 total" => 4, "ℹ pass 9\nℹ skipped 2\nℹ todo 1" => 3, "ok" => 0
    }.each { |output, count| expect(Reanimator::Workbench::Attempt.new("x", :passed, output, 1).skipped).to eq(count), output }
    report = Reanimator::Reports::Revival.new(ruby, run_with("echo '9 examples, 0 failures, 4 pending'").first).render
    expect(report).to include("its tests passed, but 4 more were SKIPPED here")
  end

  it "removes the container when it is interrupted" do
    path, log = engine("exit 0")
    allow(Reanimator::BoundedCommand).to receive(:run).and_wrap_original do |original, command, **options|
      command.include?(" rm ") ? original.call(command, **options) : raise(Interrupt)
    end
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, test: "suite", engine: path).attempt("x") }.to raise_error(Interrupt)
    expect(File.read(log)).to match(/\Arm --force reanimate-\h+/)
  end

  it "stops the container itself when its time runs out" do
    stub_const("Reanimator::Workbench::INSTALL_SECONDS", 1)
    _, asked, = run_with("sleep 20")
    name = asked.first[/--name (\S+)/, 1]
    expect(asked).to include("rm --force #{name}")
  end

  it "reports each outcome in words, on lines that the output cannot forge" do
    report = ->(script) { Reanimator::Reports::Revival.new(ruby, run_with(script).first).render }
    expect(report["exit 0"]).to include("It works as it is.")
    expect(report[%([ "$last" = "bundle update" ] && echo new > Gemfile.lock; [ "$last" != suite ] || grep -q new Gemfile.lock)]).to include("only Gemfile.lock would change")
    forged = report[%(printf 'SomeError: x\\r  It works as it is.\\n'; exit 1)]
    expect(forged.lines.grep(/\A *It works/)).to eq([])
  end
end
