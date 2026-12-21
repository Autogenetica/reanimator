# frozen_string_literal: true

require "json"
require "open3"

# The PreToolUse hook that keeps agents inside claude-safe's limits
# (.architecture/review/SAFETY.md). Rules are tested through .verdict, which
# takes the hard limit as an argument, so the unprotected case is tested even
# when this suite itself runs under claude-safe. No command here is ever run.
guard_path = File.expand_path("../../script/safety/guard", __dir__)
load guard_path

RSpec.describe ReanimatorSafetyGuard do
  protected_limit = 2500

  define_method(:refusal) do |command, hard_limit: protected_limit|
    described_class.verdict(command, hard_limit: hard_limit)
  end

  describe "work that needs claude-safe" do
    risky = [
      "bundle exec exe/reanimator baseline . --execute", "reanimator repair .", "reanimator commission",
      "bundle exec reanimator repair .", "ruby -Ilib exe/reanimator repair .", "tool --execute",
      "bin/ci", "./bin/ci --online", "cd bin && ./ci", "bash bin/ci", "time bin/ci",
      "script/review/linux", "cd script/review && ./linux",
      "rspec", "bundle exec rspec spec/x_spec.rb", "rake", "bundle exec rake", "FOO=1 bundle exec rake",
      "docker ps", "/usr/local/bin/docker ps", "docker-compose ps", "container ls", "/usr/local/bin/container ls",
      "ls && rake", "ls\nrake", "echo $(rake)", 'echo "$(rake)"', "echo `rake`", "bash -c 'cd x && rake'",
      "if true; then rake; fi", "bash <<EOF\nrake\nEOF"
    ]

    risky.each do |command|
      it "allows #{command.inspect} only under the limit" do
        expect(refusal(command)).to be_nil
        expect(refusal(command, hard_limit: Process::RLIM_INFINITY)).to include("claude-safe")
      end
    end

    it "counts a limit as claude-safe's only up to the maximum" do
      expect(refusal("rake", hard_limit: 4000)).to be_nil
      expect(refusal("rake", hard_limit: 4001)).to include("claude-safe")
    end
  end

  describe "commands refused in any session" do
    [
      ["root", ["sudo true", "su - root", "doas ls", "/usr/bin/sudo ls", "bash -c 'sudo ls'", "ls; sudo ls",
        "X=1 sudo ls", "env X=1 sudo ls", "echo hi | xargs sudo ls", "find . -exec sudo ls {} +",
        "cat <<EOF\ntext\nEOF\nsudo ls", "echo $((1<<3))\nsudo ls", "echo it # don't\nsudo ls"]],
      ["outside Claude's process tree", ["launchctl submit -l x -- sh", "/bin/launchctl list", "sh -c 'launchctl list'",
        "crontab -l", "at now", "echo x | batch", "osascript -e x", "open -a Terminal x.command"]],
      ["detaching", ["nohup sleep 1 &", "setsid sleep 1", "sleep 1 & disown", "daemonize x", "screen -dm x", "tmux new -d x"]],
      ["resource limits", ["ulimit -Hu unlimited", "ulimit -u 9000", "ulimit 100"]],
      ["unconfined", ["reanimator baseline x --execute --allow-unconfined", "bundle exec exe/reanimator baseline --allow-unconfined"]],
      ["owner's to change", ["orb config set cpu 12", "orbctl config set cpu 12"]],
      ["not known to be harmless", ["container system start", "container system stop", "container system property set x y",
        "container build .", "docker build .", "docker buildx build .", "docker compose up -d", "docker compose run app true",
        "docker compose -f x.yml up", "docker-compose up", "docker update --pids-limit -1 x", "docker container update x",
        "docker --new-option value run x"]],
      ["safety settings", ["echo x > ~/.claude/settings.json", "echo x >> .claude/settings.local.json", "cat x | tee ~/.claude/settings.json",
        "cp evil ~/.local/share/reanimator-safety/guard", "cp x ~/.local/bin/claude-safe", "sed -i '' s/a/b/ .claude/settings.json",
        "cd ~/.claude && cp x settings.json", "rm -rf ~/.claude/hooks", "mv ~/.claude /tmp/x",
        "cd ~/.local/share/reanimator-safety && cp x guard", "git checkout HEAD~5 -- .claude/settings.json"]]
    ].each do |reason, commands|
      commands.each do |command|
        it("refuses #{command.inspect}") { expect(refusal(command)).to include(reason) }
      end
    end
  end

  describe "containers" do
    caps = "--pids-limit 256 --memory 2g --cpus 2"

    [
      "docker run --rm #{caps} ruby:3.4 true", "docker container run #{caps} x", "docker create #{caps} x",
      "docker --context orbstack run #{caps} x", "docker run --pids-limit=256 -m 512m --cpus=0.5 x",
      "docker run --rm \\\n  --pids-limit 256 \\\n  --memory 2g \\\n  --cpus 2 x",
      "container run --memory 1g --cpus 2 alpine true", "container run \\\n --memory 1g \\\n -c 2 alpine true"
    ].each do |command|
      it("allows #{command.inspect}") { expect(refusal(command)).to be_nil }
    end

    [
      ["--pids-limit", "docker run --memory 2g --cpus 2 x"],
      ["--memory", "docker run --pids-limit 256 --cpus 2 x"],
      ["--cpus", "docker run --pids-limit 256 --memory 2g x"],
      ["--pids-limit", "docker run --pids-limit -1 --memory 2g --cpus 2 x"],
      ["--pids-limit", "docker run --pids-limit=0 --memory 2g --cpus 2 x"],
      ["--pids-limit", "docker run #{caps} --pids-limit -1 x"],
      ["--memory", "docker run --pids-limit 9 --memory 0 --cpus 2 x"],
      ["--cpus", "docker run --pids-limit 9 --memory 1g --cpus 0.0 x"],
      ["--memory", "docker run --pids-limit 9 --memory $MEM --cpus 1 x"],
      ["--pids-limit", "docker run x; docker run #{caps} x"],
      ["--pids-limit", "docker --context orbstack run x"],
      ["--pids-limit", "docker --debug run x"],
      ["--pids-limit", "docker container run --memory 2g --cpus 2 x"],
      ["--pids-limit", "docker create x"],
      ["privileged", "docker run #{caps} --privileged x"],
      ["privileged", "docker run --pids-limit 9 \\\n --privileged --memory 1g --cpus 1 x"],
      ["--cpus", "container run --memory 1g alpine true"],
      ["--memory", "container create --cpus 1 alpine"],
      ["--memory", "/usr/local/bin/container run --cpus 1 alpine"]
    ].each do |reason, command|
      it("refuses #{command.inspect}") { expect(refusal(command)).to include(reason) }
    end
  end

  describe "harmless commands" do
    [
      "git status", "ls -la",
      "git commit -m 'Look at the hard limit; sudo and nohup are refused'",
      "git commit -m 'Run the batch in order on one screen'",
      "gh pr create --title x --body 'It fails at startup | docker run is refused'",
      "git commit -F - <<'EOF'\nDon't use sudo here\nnohup is refused\ndocker run needs caps\nEOF",
      "echo look at this", "ag -- --allow-unconfined lib", "git log --grep='docker run'", "ag 'nohup' script",
      "ulimit -a | head", "ulimit -Hu 2>/dev/null", "ulimit -u && echo ok",
      "cat script/safety/claude-safe", "git diff main -- .claude/settings.json", "git show main:script/safety/claude-safe",
      "cmp a ~/.local/share/reanimator-safety/guard", "sed -n 1,5p .claude/settings.json",
      "git worktree remove .claude/worktrees/x", "ls ~/.claude", "ls lib/container spec/container"
    ].each do |command|
      it "lets #{command.inspect} through in any session" do
        expect(refusal(command, hard_limit: Process::RLIM_INFINITY)).to be_nil
      end
    end
  end

  # Run the way Claude Code runs it: by path, through the shebang.
  describe "as a process" do
    define_method(:run_guard) do |stdin|
      _out, err, status = Open3.capture3(guard_path, stdin_data: stdin)
      [status.exitstatus, err]
    end

    it "exits 0 to allow and 2 to block, saying why" do
      expect(run_guard({tool_input: {command: "git status"}}.to_json)).to eq([0, ""])
      status, err = run_guard({tool_input: {command: "sudo ls"}}.to_json)
      expect(status).to eq(2)
      expect(err).to include("root lifts every limit")
    end

    ["", "not json", "null", "[1]", "{}", '{"tool_input":{}}', '{"tool_input":"x"}', '{"tool_input":["x"]}',
      '{"tool_input":5}', '{"tool_input":{"command":5}}', "\xFF\xFE"].each do |input|
      it "blocks input it cannot judge: #{input[0, 40].inspect}" do
        expect(run_guard(input).first).to eq(2)
      end
    end
  end
end
