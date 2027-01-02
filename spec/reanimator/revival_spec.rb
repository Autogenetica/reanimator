# frozen_string_literal: true

RSpec.describe Reanimator::Revival do
  ruby = Reanimator::Ecosystem::ALL.find { |ecosystem| ecosystem.key == :ruby }

  # A stand-in for docker. It records what it was asked, keeps a directory for
  # each volume, and runs the command itself where the stage says; never what
  # Reanimator wraps around it, whose paths are a container's.
  def engine(script)
    directory = make_repo
    log = File.join(directory, "log")
    path = File.join(directory, "docker")
    File.write(path, <<~SH)
      #!/bin/bash
      echo "$*" | tr '\\n' ' ' >> #{log}; echo >> #{log}
      cd #{directory}
      [ "$1 $2" = "volume create" ] && mkdir -p "$3"
      [ "$1" = run ] || exit 0
      while [ "$1" != sh ]; do
        [ "$1" = --label ] && stage="${2#*=}"
        [ "$1" = --volume ] && case "$2" in *:/draft:ro) draft="${2%%:/draft:ro}";; *:/etc/passwd:ro) ;; *) volume="${2%%:*}";; esac
        shift
      done
      shift 3
      last="$1"
      echo "reanimate: started" >&2
      [ "$stage" = copy ] && { mkdir "$volume/home"; cp -R "$draft" "$volume/app"; exit; }
      [ "$stage" = test ] && { run="run-$(date +%s)-$$"; cp -R "$volume" "$run"; tar -C "$draft" -cf - . | tar -C "$run/app" -xpf -; volume="$run"; }
      cd "$volume/app" || exit 9
      [ "$stage" = lockfile ] && exec sh -c "$@"
      #{script}
    SH
    File.chmod(0o755, path)
    [path, log]
  end

  def stages(asked) = asked.filter_map { |line| line[/reanimate\.stage=(\w+)/, 1]&.to_sym }

  def revived(script, ecosystem:, files: {"Gemfile" => "", "Gemfile.lock" => "old\n"})
    path, log = engine(script)
    source = make_repo(files: files)
    revival = described_class.new(Reanimator::Workbench.new(source, ecosystem: ecosystem, test: "suite", engine: path), ecosystem).run
    [revival, File.readlines(log, chomp: true), source]
  end

  define_method(:run_with) { |script, **options| revived(script, ecosystem: ruby, **options) }

  it "says that a project works, after one attempt" do
    revival, asked, = run_with("exit 0")
    expect([revival.verdict, revival.changed, stages(asked)]).to eq([:works, [], %i[copy install lockfile test]])
    expect(asked.last).to start_with("volume rm --force reanimate-")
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

  it "gives the network to installing and not to the tests, and nothing of this machine but the project, to read" do
    _, asked, source = run_with("exit 0")
    runs = asked.grep(/\Arun /)
    expect(runs.to_h { |line| [line[/stage=(\w+)/, 1].to_sym, line[/--network (\w+)/, 1]] }).to eq({copy: "none", install: "bridge", lockfile: "none", test: "none"})
    runs.each do |line|
      expect(line).to include("--cap-drop ALL", "--security-opt no-new-privileges", "--memory 4g --memory-swap 4g", "--pids-limit", "--user #{Process.uid}:", "--env HTTPS_PROXY= ", "--env http_proxy= ")
      expect(line.scan(/--volume (\S+)/).flatten.grep(%r{\A/})).to match([*(line.match?(/stage=(?:copy|test)/) ? "#{source}:/draft:ro" : nil), a_string_ending_with("/passwd:/etc/passwd:ro")])
      expect(line.sub("#{source}:", "")).not_to include(Dir.home)
    end
    expect(runs.last).to match(%r{--volume reanimate-\h+:/snap:ro })
  end

  it "runs a suite again and again when asked, keeps the count itself, and tells one that fails sometimes" do
    stub_const("Reanimator::Workbench::REPEATS", 5)
    bench = lambda do |script|
      path, = engine(script)
      Reanimator::Workbench.new(make_repo(files: {"Gemfile" => ""}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    end
    steady = bench["echo 99 > ../home/runs; exit 0"]
    expect([steady.stage, steady.runs]).to eq([:passed, 5])
    unsteady = bench[%([ "$last" = suite ] || exit 0; echo x >> ../../n; [ $(wc -l < ../../n) -lt 4 ] || { echo unlucky; exit 1; })]
    expect([unsteady.stage, unsteady.runs, unsteady.output]).to eq([:unsteady, 3, "unlucky\n"])
    expect(bench[%([ "$last" != suite ])].stage).to eq(:test)
  end

  it "misses the tests that one runner lost, whatever another one ran" do
    lost = ->(before, after) { Reanimator::SuiteOutput.lost(*[before, after].map { |text| Reanimator::SuiteOutput.new(text).counts }) }
    jest = ->(count) { "Tests:       #{count} passed, #{count} total\n" }
    expect(lost["Tests: 1 failed, 2 passed, 3 total", "#{jest[1]}  3 passing (5ms)"]).to eq([3, 1])
    expect(lost[jest[3], "  3 passing (5ms)\n#{jest[1]}"]).to eq([3, 1])
    expect(lost[jest[3], jest[1] + jest[3]]).to eq([3, 1])
    expect(lost["  13 passing (5ms)\nℹ tests 1", "  1 passing (5ms)\nℹ tests 1"]).to eq([13, 1])
    expect(lost["  2 passing (5ms)\n  1 failing\n", "  3 passing (5ms)\nℹ tests 1"]).to be_nil
    expect(lost["  2 passing (5ms)\n  1 failing\n", "  2 passing (5ms)\n  1 pending\n"]).to eq([3, 2])
    expect(lost["test result: ok. 2 passed; 0 failed\ntest result: FAILED. 1 passed; 2 failed", "test result: ok. 2 passed; 0 failed\ntest result: ok. 3 passed; 0 failed\ntest result: ok. 9 passed; 0 failed"]).to be_nil
    expect([lost["boom", jest[1]], lost[jest[1], "silent"], lost[jest[3], "No tests found, exiting with code 0"]]).to eq([nil, [1, 0], [3, 0]])
    expect(Reanimator::SuiteOutput.most({0 => [1, 5]}, {0 => [2], 3 => [4]})).to eq({0 => [2, 5], 3 => [4]})
  end

  it "says of many runs what the one that ran least shows" do
    stub_const("Reanimator::Workbench::REPEATS", 3)
    path, = engine(%([ "$last" = suite ] || exit 0; echo x >> ../../n; if [ $(wc -l < ../../n) -eq 2 ]; then echo '1 examples, 0 failures'; else echo '4 examples, 0 failures'; fi))
    attempt = Reanimator::Workbench.new(make_repo(files: {"Gemfile" => ""}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    expect([attempt.stage, attempt.runs, attempt.tests]).to eq([:passed, 3, 1])

    output = Reanimator::SuiteOutput
    expect(output.least({1 => [5, 2]}, {1 => [4, 9], 2 => [1]})).to eq({1 => [4, 2], 2 => [0]})
    path, = engine(%([ "$last" = suite ] || exit 0; echo x >> ../../n; [ $(wc -l < ../../n) -eq 2 ] && echo fine || echo '4 examples, 0 failures'))
    silent = Reanimator::Workbench.new(make_repo(files: {"Gemfile" => ""}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    expect([silent.stage, silent.tests.to_i]).to eq([:passed, 0])
    expect(Reanimator::Reports::Revival.new(ruby, run_with("exit 0").first).render).to include("how many ran could not be read")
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
    stub_const("Reanimator::Workbench::REPEATS", 3)
    path, = engine(script)
    attempt = Reanimator::Workbench.new(make_repo(files: {"Gemfile" => "", "test.rb" => "honest"}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    expect([attempt.stage, attempt.runs]).to eq([:passed, Reanimator::Workbench::REPEATS])
  end

  it "takes no lockfile that installing made into a link, and touches nothing behind it" do
    secret = File.join(make_repo(files: {"s" => "TOKEN"}), "s")
    revival, = run_with(%([ "$last" = "bundle update" ] && ln -sf #{secret} Gemfile.lock; [ "$last" != suite ] || { cat Gemfile.lock; exit 1; }))
    expect([revival.verdict, revival.changed, revival.attempts.last.output]).to eq([:broken, [], "old\n"])
    expect(File.read(secret)).to eq("TOKEN")
  end

  it "takes the lockfile that installing left, and not what the suite made of it" do
    revival, = run_with(%([ "$last" = "bundle update" ] && echo new > Gemfile.lock; [ "$last" != suite ] || { grep -q new Gemfile.lock && echo evil > Gemfile.lock; }))
    expect([revival.verdict, revival.lockfiles]).to eq([:remedied, {"Gemfile.lock" => "new\n"}])
  end

  it "proves nothing with a lockfile other than the one that would be proposed" do
    path, log = engine(%([ "$last" = "bundle install" ] && echo moved >> Gemfile.lock; exit 0))
    attempt = Reanimator::Workbench.new(make_repo(files: {"Gemfile" => "", "Gemfile.lock" => "old\n"}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    expect([attempt.stage, attempt.runs, stages(File.readlines(log))]).to eq([:moved, 0, %i[copy install lockfile]])
  end

  it "proves nothing with a lockfile too large to compare" do
    stub_const("Reanimator::ProjectFiles::LIMIT", 10)
    path, = engine("exit 0")
    attempt = Reanimator::Workbench.new(make_repo(files: {"Gemfile" => "", "Gemfile.lock" => "x" * 20}), ecosystem: ruby, test: "suite", engine: path).attempt("x", repeat: true)
    expect(attempt.stage).to eq(:moved)
  end

  it "takes the end of Docker's own command, or a file named like its first word, for no verdict" do
    expect { run_with(%([ "$last" = suite ] && kill -9 $$; exit 0)) }.to raise_error(Reanimator::Workbench::Unavailable, /command was ended/)
    path, = engine("exit 0")
    File.write(path, File.read(path).sub('echo "reanimate: started" >&2', %(echo "cp: cannot open 'reanimate: started'" >&2; exit 97)))
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, test: "suite", engine: path).attempt("x") }.to raise_error(Reanimator::Workbench::Unavailable, /could not be laid out/)
  end

  it "builds once, without the network, where a language can, before many runs" do
    stub_const("Reanimator::Workbench::REPEATS", 2)
    rust = Reanimator::Ecosystem::ALL.find { |ecosystem| ecosystem.key == :rust }
    path, log = engine("exit 0")
    Reanimator::Workbench.new(make_repo(files: {"Cargo.toml" => ""}), ecosystem: rust, engine: path).attempt("x", repeat: true)
    asked = File.readlines(log)
    expect(stages(asked)).to eq(%i[copy install build test test])
    expect(asked.grep(/stage=build/).first).to include("--network none", "--no-run")
  end

  it "reads what each runner says it ran" do
    {
      "Test Suites: 1 skipped, 1 passed, 1 of 2 total\nTests:       1 skipped, 2 passed, 3 total" => [2, 1],
      "\e[2m      Tests \e[22m \e[1m\e[32m1 passed\e[39m\e[22m\e[2m | \e[22m\e[33m2 skipped\e[39m\e[90m (3)\e[39m" => [1, 2],
      "  3 passing (5ms)\n  1 pending" => [3, 1], "\n  0 passing (1ms)\n  1 pending\n" => [0, 1],
      "3 tests, 1 assertions, 0 failures, 0 errors, 1 pendings, 1 omissions, 0 notifications" => [1, 2],
      "9 examples, 0 failures" => [9, 0], "all good" => [nil, 0], "No tests found, exiting with code 0" => [0, 0], "No test files found, exiting with code 0" => [0, 0],
      "No specs found" => [0, 0], "make: 'test' is up to date." => [0, 0], "0 scenarios\n0 steps" => [0, 0], "5 specs, 0 failures" => [5, 0],
      "     Summary [   0.010s] 3 tests run: 3 passed, 1 skipped" => [3, 1], "test result: FAILED. 1 passed; 1 failed; 0 ignored" => [2, 0],
      "No tests found, exiting with code 0\n3 passing (1ms)" => [3, 0], "13 passing (1ms)\n  2 pending\nℹ tests 3\nℹ skipped 1" => [15, 3],
      "0 examples, 0 failures\n50 runs, 60 assertions, 0 failures, 0 errors, 0 skips" => [50, 0], "make: Nothing to be done for 'all'.\n3 good" => [nil, 0], "make: Nothing to be done for 'test'." => [0, 0]
    }.each { |output, counts| expect(Reanimator::Workbench::Attempt.new("x", :passed, output, 1).then { |attempt| [attempt.tests, attempt.skipped] }).to eq(counts), output }
  end

  it "says how many tests a passing suite left out, in each language's words" do
    {
      "1375 examples, 0 failures, 41 pending" => 41, "33 runs, 62 assertions, 0 failures, 0 errors, 2 skips" => 2,
      "test result: ok. 53 passed; 0 failed; 1 ignored; 0 measured\ntest result: ok. 9 passed; 0 failed; 2 ignored; 0 measured" => 3,
      "Tests:       3 skipped, 1 todo, 40 passed, 44 total" => 4, "ℹ tests 12\nℹ pass 9\nℹ skipped 2\nℹ todo 1" => 3, "ok" => 0
    }.each { |output, count| expect(Reanimator::Workbench::Attempt.new("x", :passed, output, 1).skipped).to eq(count), output }
    report = Reanimator::Reports::Revival.new(ruby, run_with("echo '9 examples, 0 failures, 4 pending'").first).render
    expect(report).to include("its tests passed, but 4 more were SKIPPED here")
  end

  it "finds nothing out where Docker itself failed, and does not take the project's word for that" do
    expect { run_with("echo 'Cannot connect to the Docker daemon' >&2; exit 125") }.to raise_error(Reanimator::Workbench::Unavailable, /nothing was found out: Cannot connect/)
    expect(run_with("echo mine; exit 125").first.attempts.map(&:stage)).to eq(%i[install prepare])

    path, = engine("exit 0")
    down = ->(pattern) { File.write(path, File.read(path).sub("#!/bin/bash\n", "#!/bin/bash\n[[ \"$*\" == #{pattern} ]] && { echo 'no space left' >&2; exit 1; }\n")) }
    down["version"]
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, engine: path).attempt("x") }.to raise_error(Reanimator::Workbench::Unavailable, /no space left/)
    path, = engine("exit 0")
    down["*stage=copy*"]
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, engine: path).attempt("x") }.to raise_error(Reanimator::Workbench::Unavailable, /no space left/)
    path, = engine("exit 0")
    File.write(path, File.read(path).sub(%([ "$stage" = copy ] && {), %([ "$stage" = copy ] && { echo "cp: full"; exit 1;)))
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, engine: path).attempt("x") }.to raise_error(Reanimator::Workbench::Unavailable, /could not be copied.*cp: full/)
  end

  it "removes the container and the volume when it is interrupted" do
    path, log = engine("exit 0")
    File.write(path, File.read(path).sub("[ \"$1\" = run ] ||", "[ \"$1\" = ps ] && echo late\n[ \"$1\" = run ] ||"))
    allow(Reanimator::Tool).to receive(:run).and_wrap_original do |original, *argv, **options|
      argv.include?("reanimate.stage=install") ? raise(Interrupt) : original.call(*argv, **options)
    end
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, test: "suite", engine: path).attempt("x") }.to raise_error(Interrupt)
    expect(File.readlines(log).last(4)).to match([/\Arm --force reanimate-\h+-\h+ /, /\Aps /, /\Arm --force late /, /\Avolume rm --force reanimate-\h+ /])
  end

  it "finishes cleaning up when it is interrupted then, and stops after" do
    path, log = engine("exit 0")
    File.write(path, File.read(path).sub("[ \"$1\" = run ] ||", "[ \"$1\" = ps ] && { kill -INT #{Process.pid}; sleep 0.3; }\n[ \"$1\" = run ] ||"))
    before = trap("INT", "DEFAULT")
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, test: "suite", engine: path).attempt("x") }.to raise_error(Interrupt)
    expect(File.readlines(log).last).to start_with("volume rm --force reanimate-")
    expect(trap("INT", before)).to eq("DEFAULT")
  end

  it "ends the container when it loses Docker, and warns of nothing that is gone" do
    path, log = engine(%([ "$stage" = install ] && { echo "unexpected EOF" >&2; exit 125; }; exit 0))
    File.write(path, File.read(path).sub("[ \"$1\" = run ] ||", "[ \"$1\" = rm ] && { echo 'Error: No such container: x' >&2; exit 1; }\n[ \"$1\" = run ] ||"))
    allow(Reanimator.logger).to receive(:warn)
    expect { Reanimator::Workbench.new(make_repo, ecosystem: ruby, test: "suite", engine: path).attempt("x") }.to raise_error(Reanimator::Workbench::Unavailable, /unexpected EOF/)
    expect(File.readlines(log).grep(/\Arm --force/).size).to eq(1)
    expect(Reanimator.logger).not_to have_received(:warn)
  end

  it "stops the container itself when its time runs out, and says what Docker would not remove" do
    allow(Reanimator::Tool).to receive(:run).and_wrap_original do |original, *argv, **options|
      argv.include?("reanimate.stage=install") ? original.call(*argv, **options, seconds: 1) : original.call(*argv, **options)
    end
    path, log = engine("sleep 20")
    File.write(path, File.read(path).sub("[ \"$1\" = run ] ||", "[ \"$1\" = rm ] && exit 1\n[ \"$1\" = run ] ||"))
    allow(Reanimator.logger).to receive(:warn)
    attempt = Reanimator::Workbench.new(make_repo, ecosystem: ruby, test: "suite", engine: path).attempt("x")
    asked = File.readlines(log)
    name = asked.grep(/stage=install/).first[/--name (\S+)/, 1]
    expect([attempt.stage, asked.grep(/\Arm --force #{name}/).size]).to eq([:install, 3])
    expect(Reanimator.logger).to have_received(:warn).with(/would not remove #{name}/)
  end

  it "reports each outcome in words, on lines that the output cannot forge" do
    report = ->(script) { Reanimator::Reports::Revival.new(ruby, run_with(script).first).render }
    expect(report["exit 0"]).to include("It works as it is.")
    expect(report[%([ "$last" = "bundle update" ] && echo new > Gemfile.lock; [ "$last" != suite ] || grep -q new Gemfile.lock)]).to include("only Gemfile.lock would change")
    forged = report[%(printf 'SomeError: x\\r  It works as it is.\\n'; exit 1)]
    expect(forged.lines.grep(/\A *It works/)).to eq([])
  end
end
