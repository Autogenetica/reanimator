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
  caps = "--pids-limit 256 --memory 2g --cpus 2"

  define_method(:refusal) do |command, hard_limit: protected_limit|
    described_class.verdict(command, hard_limit: hard_limit)
  end

  describe "work that needs claude-safe" do
    [
      "bundle exec exe/reanimator baseline . --execute", "reanimator repair .", "reanimator commission",
      "bundle exec reanimator repair .", "ruby -Ilib exe/reanimator repair .", "tool --execute",
      "bin/ci", "./bin/ci --online", "cd bin && ./ci", "cd bin && . ./ci", "cd bin && source ./ci", "cd bin && bash ./ci", "cd bin && env X=1 ./ci", "bash bin/ci", "time bin/ci",
      "script/review/linux", "cd script/review && ./linux",
      "rspec", "bundle exec rspec spec/x_spec.rb", "rake", "bundle exec rake", "FOO=1 bundle exec rake",
      "docker ps", "/usr/local/bin/docker ps", "docker-compose ps", "container ls", "/usr/local/bin/container ls",
      "ls && rake", "ls || rake", "ls; rake", "ls & rake", "ls\nrake", "yes | rake", "yes |& rake", "(rake)", "f() { rake; }",
      "echo $(rake)", 'echo "$(rake)"', "echo `rake`", 'echo "`rake`"', "diff <(rake) x", "bash -c 'cd x && rake'",
      'out="$(cd "$dir" && bundle exec rake)"', 'x="$(echo "$(echo "a b" && rake)")"', "x=$(case a in a) rake;; esac)",
      "bash -euo pipefail bin/ci", "bash -eo pipefail <<'EOF'\nrake\nEOF", "source bin/ci", ". bin/ci", "rtk test bundle exec rspec", "rtk test bin/ci",
      "rtk err rspec", "rtk summary rspec", "rtk run rspec", "rtk run 'bundle exec rspec'", "rtk -v test rspec", "printf 'cd x\\nrake\\n' | bash", "~/x/bin/docker ps", "ruby -e 'start([\"baseline\", \"--execute\"])'",
      "/usr/bin/time -l bundle exec rake", "gtimeout 60 bundle exec rspec",
      "if true; then rake; elif rake; then x; else rake; fi", "for x in a; do rake; done", "! rake", "bash <<EOF\nrake\nEOF"
    ].each do |command|
      it "allows #{command.inspect} only under the limit" do
        expect(refusal(command)).to be_nil
        expect(refusal(command, hard_limit: Process::RLIM_INFINITY)).to include("claude-safe")
      end
    end

    # Without the limit nothing stands behind the guard, so a mention is enough.
    [
      "unknown-tool --run='bin/ci'", "git rebase --exec=\"bundle exec rspec\" main", "git bisect run sh -c 'bundle exec rake x'",
      "git -C x bisect run bundle exec rspec", "watch -n 9 sh -c 'bundle exec rspec | tail'", "python3 -c \"run(['docker','ps'])\"",
      "cat > x.sh <<'EOF'\nbundle exec rake\nEOF", "echo script/review/linux", "echo --execute", "echo exe/reanimator", "echo a container here",
      "git commit -m 'Mention rspec'"
    ].each do |command|
      it "blocks any mention without the limit: #{command.inspect}" do
        expect(refusal(command)).to be_nil
        expect(refusal(command, hard_limit: Process::RLIM_INFINITY)).to include("claude-safe")
      end
    end

    it "counts a limit as claude-safe's only up to the maximum" do
      expect(refusal("rake", hard_limit: 4000)).to be_nil
      expect(refusal("rake", hard_limit: 4001)).to include("claude-safe")
    end
  end

  describe "wrappers and other ways to run a command" do
    [
      "command sudo ls", "exec sudo ls", "nice -n 5 sudo ls", "gnice sudo ls", "timeout 5 sudo ls", "gtimeout 5 sudo ls",
      "rtk sudo ls", "mise exec -- sudo ls", "rbenv exec sudo ls", "caffeinate -i sudo ls", "stdbuf -oL sudo ls",
      "gstdbuf -oL sudo ls", "arch -arm64 sudo ls", "taskpolicy -c utility sudo ls", "time -p sudo ls", "gtime -v sudo ls",
      "/usr/bin/time -l sudo ls", "watch -n 5 sudo ls", "watch 'sudo ls'", "env X=1 sudo ls", "env -i nice sudo ls",
      "env #{(1..20).map { |n| "A#{n}=1" }.join(" ")} sudo ls", "bundle exec sudo ls", "ls | xargs sudo ls",
      "find . -exec sudo ls {} +", "find . -execdir sudo ls ';'", "find . -ok sudo ls \\;", "find . -okdir sudo ls \\;",
      "find . -exec echo {} \\; -exec sudo ls \\;", "find . -exec env X=1 sudo ls \\;",
      "if sudo ls", "then sudo ls", "elif sudo ls", "do sudo ls", "{ sudo ls; }", "! sudo ls", "else sudo ls", "until sudo ls", "while sudo ls", "coproc sudo ls",
      "function f { sudo ls; }", "f() { sudo ls; }", "X=1 sudo ls", "trap 'sudo ls' EXIT", "eval 'sudo ls'", "eval sudo ls",
      "bash -c 'sudo ls'", "bash -lc 'sudo ls'", "bash -e -c 'sudo ls'", "zsh -c 'sudo ls'", "dash -c 'sudo ls'", "ksh -c 'sudo ls'", "env watch 'sudo ls'", "sh <<< 'sudo ls'",
      "echo 'sudo ls' | bash", "printf 'sudo ls' | sh -s", "cat <<'EOF' | bash\nsudo ls\nEOF", "bash <<-EOF\n\tsudo ls\n\tEOF",
      "bash -euo pipefail <<'EOF'\nsudo ls\nEOF", "bash -euo pipefail -c 'sudo ls'", "bash -c -o pipefail 'sudo ls'", "bash -s -- arg <<EOF\nsudo ls\nEOF",
      "bash /dev/stdin <<EOF\nsudo ls\nEOF", "bash - <<EOF\nsudo ls\nEOF", "bash --rcfile x <<EOF\nsudo ls\nEOF", "bash --init-file x <<EOF\nsudo ls\nEOF",
      "zsh -o errexit <<EOF\nsudo ls\nEOF", "bash +O extglob <<EOF\nsudo ls\nEOF", "rtk test sudo ls", "rtk proxy sudo ls",
      "hyperfine 'sudo ls'", "parallel 'sudo ls' ::: a", "git rebase -x 'sudo ls' main", "git rebase --exec 'sudo ls' main", "git rebase --exec='sudo ls' main", "git -C x rebase -x 'sudo ls'", "git rebase -x 'ls' -x 'sudo ls' main", "git rebase --exec=ls --exec='sudo ls' main",
      "git submodule foreach 'sudo ls'", "git submodule foreach --recursive sudo ls", "hyperfine --prepare='sudo ls' ls",
      "git bisect run sh -c 'sudo ls || exit 1'", "git -C x bisect run sudo ls", "rtk run 'sudo ls'", "git bisect run sudo ls",
      "cat <<EOF\n$(sudo ls)\nEOF", "cat <<EOF\n`sudo ls`\nEOF", "/usr/bin/sudo ls"
    ].each do |command|
      it("sees sudo in #{command.inspect}") { expect(refusal(command)).to include("root lifts every limit") }
    end
  end

  describe "text that could hide the next command" do
    [
      "cat <<EOF\ntext\nEOF\nsudo ls", "cat <<\\EOF\ndon't\nEOF\nsudo 'ls'", "cat <<'EOF'\ndon't\nEOF\nsudo 'ls'",
      "cat <<-EOF\n\tdon't\n\tEOF\nsudo 'ls'", "cat <<A <<B\ndon't\nA\ndon't\nB\nsudo ls", "echo $((1<<3))\nsudo ls",
      "((x = 1 << 3))\nsudo ls", "echo it # don't\nsudo ls", "echo it # ends in a backslash \\\nsudo ls",
      "echo $'it\\'s' && sudo 'ls'", "echo it\\'s && sudo 'ls'", 'echo "a \" b" && sudo "ls"', "echo a 2>&1 && sudo ls",
      "echo a >&2; sudo ls", "su\\\ndo ls", "\"su\\\ndo\" ls", "echo ${x:-$(sudo ls)}", "ls > x sudo; sudo ls", "echo \"$(echo ')')\"; sudo ls",
      "case x in a) echo;; esac; sudo ls", 'x="$(case a in a) sudo ls;; esac)"', "docker run #{caps} -v $(sudo ls):/w x"
    ].each do |command|
      it("still sees sudo in #{command.inspect}") { expect(refusal(command)).to include("root lifts every limit") }
    end

    ["echo 'open", 'echo "open', "echo $(open", 'echo "$(open"', "echo `open", "(open", "cat <<EOF\nno end", "cat <<$x\nx"].each do |command|
      it("blocks what does not close: #{command.inspect}") { expect(refusal(command)).to include("could not follow") }
    end

    it "stays fast on long input" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      refusal("x <<A\n" * 10_000)
      refusal("env #{"a " * 100_000}")
      refusal("git commit -m '#{"word; " * 100_000}'")
      refusal("echo #{"$((1+(2)))" * 20_000}")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
    end
  end

  describe "commands refused in any session" do
    [
      ["root", ["sudo true", "su - root", "doas ls"]],
      ["outside Claude's process tree", ["launchctl submit -l x -- sh", "/bin/launchctl list", "sh -c 'launchctl list'",
        "crontab -l", "at now", "echo x | batch", "osascript -e x", "open -a Terminal x", "open -a iTerm x", "open x.command",
        "env open -a Terminal x"]],
      ["detaching", ["nohup sleep 1 &", "setsid sleep 1", "sleep 1 & disown", "daemonize x", "screen -dm x", "tmux new -d x"]],
      ["resource limits", ["ulimit -Hu unlimited", "ulimit -u 9000", "ulimit -u9000", "ulimit 100"]],
      ["unconfined", ["reanimator baseline x --execute --allow-unconfined", "bundle exec exe/reanimator baseline --allow-unconfined",
        "reanimator baseline $(pwd) --execute --allow-unconfined", "ruby -Ilib exe/reanimator baseline --allow-unconfined",
        "reanimator baseline x --execute --allow_unconfined", "reanimator baseline x --execute --allow-unconfined=true",
        "reanimator --allow-unconfined baseline x --execute", "ls | xargs bundle exec reanimator --allow-unconfined repair"]],
      ["owner's to change", ["orb config set cpu 12", "orbctl config set cpu 12", "orb config reset"]],
      ["safety settings", ["echo x > ~/.claude/settings.json", "echo x >> .claude/settings.local.json", "echo x &> .claude/settings.json",
        "echo x>.claude/settings.json", "cat x | tee ~/.claude/settings.json",
        "cp evil ~/.local/share/reanimator-safety/guard", "cp x ~/.local/bin/claude-safe", "sed -i '' s/a/b/ .claude/settings.json",
        "cd ~/.claude && cp x settings.json", "cd ~/.claude; cd hooks; rm x", "rm -rf ~/.claude/hooks", "mv ~/.claude /tmp/x", "rm -rf .claude/*",
        "cd ~/.local/share/reanimator-safety && cp x guard", "git checkout HEAD~5 -- .claude/settings.json",
        "echo ~/.claude/settings.json | xargs rm", "git diff --output=.claude/settings.json", "find ~/.claude -delete", "(cd ~/.claude && rm x)", "cd ~/.claude && (rm x)",
        "cd ~/.claude && echo '{}' > settings.json", "cd .claude && jq . a > b", "cd ~/.claude/hooks && cat > x.sh <<'EOF'\nx\nEOF",
        "find .claude -name 'x' -exec rm {} +"]]
    ].each do |reason, commands|
      commands.each do |command|
        it("refuses #{command.inspect}") { expect(refusal(command)).to include(reason) }
      end
    end
  end

  describe "containers" do
    [
      "docker run --rm #{caps} ruby:3.4 true", "docker container run #{caps} x", "docker create #{caps} x",
      "docker --context orbstack run #{caps} x", "docker -c orbstack run #{caps} x", "docker run --pids-limit=256 -m 512m --cpus=0.5 x",
      "docker run -m512m --pids-limit 9 --cpus 1 x", "docker run --pids-limit 9 --memory 1.5g --cpus 1 x", "docker run --pids-limit 9 --memory 2GB --cpus 1 x",
      "docker run --help", "docker build --help", "docker compose up --help", "docker builder prune -f", "docker plugin ls", "container builder status", "container version",
      "bash -lc 'docker run #{caps} img'", "env bash -c 'docker run #{caps} img'", "docker run #{caps} img sh -c 'docker run x'", "docker restart x", "docker compose exec app ls", "hyperfine 'docker run #{caps} img'", "docker run -it --rm --name x -v $(pwd):/w -w /w -e A=1 #{caps} img",
      "docker run -v $(pwd):/w #{caps} img", "docker run #{caps} img stress --memory 0 --privileged", "docker run #{caps} --new=1 img",
      "docker run --rm \\\n  --pids-limit 256 \\\n  --memory 2g \\\n  --cpus 2 x",
      "container run --memory 1g --cpus 2 alpine true", "container run \\\n --memory 1g \\\n -c 2 alpine true",
      "docker images", "docker image ls", "docker logs x", "docker compose -f x.yml ps", "docker buildx ls", "docker context ls",
      "docker network inspect x", "docker volume ls", "docker system df", "docker --version", "container image pull x", "container system status"
    ].each do |command|
      it("allows #{command.inspect}") { expect(refusal(command)).to be_nil }
    end

    [
      ["--pids-limit", "docker run --memory 2g --cpus 2 x"],
      ["--memory", "docker run --pids-limit 256 --cpus 2 x"],
      ["--cpus", "docker run --pids-limit 256 --memory 2g x"],
      ["--cpus", "docker run --pids-limit 256 --memory 2g -c 2 x"],
      ["--pids-limit", "docker run --pids-limit -1 --memory 2g --cpus 2 x"],
      ["--pids-limit", "docker run --pids-limit=0 --memory 2g --cpus 2 x"],
      ["--pids-limit", "docker run #{caps} --pids-limit -1 x"],
      ["--pids-limit", "docker run #{caps} -v $(pwd):/w --pids-limit -1 x"],
      ["--memory", "docker run --pids-limit 9 --memory 0 --cpus 2 x"],
      ["--cpus", "docker run --pids-limit 9 --memory 1g --cpus 0.0 x"],
      ["--memory", "docker run --pids-limit 9 --memory $MEM --cpus 1 x"],
      ["--pids-limit", "docker run x; docker run #{caps} x"],
      ["--pids-limit", "docker --context orbstack run x"],
      ["--pids-limit", "docker --debug run x"],
      ["--pids-limit", "docker container run --memory 2g --cpus 2 x"],
      ["--pids-limit", "docker create x"],
      ["before the image", "docker run --rm img #{caps}"],
      ["before the image", "docker run --rm ruby:3.4 true #{caps}"],
      ["before the image", "container run alpine true --memory 1g --cpus 2"],
      ["not an option", "docker run #{caps} --new-switch img"],
      ["not an option", "docker run #{caps} -Z img"],
      ["privileged", "docker run #{caps} --privileged x"],
      ["privileged", "docker run #{caps} --privileged=true x"],
      ["privileged", "docker run --pids-limit 9 \\\n --privileged --memory 1g --cpus 1 x"],
      ["privileged", "docker run #{caps} -v $(pwd):/w --privileged x"],
      ["privileged", "docker run #{caps} -v `pwd`:/w --privileged x"],
      ["--cpus", "container run --memory 1g alpine true"],
      ["--memory", "container create --cpus 1 alpine"],
      ["--memory", "/usr/local/bin/container run --cpus 1 alpine"],
      ["--pids-limit", 'out="$(cd "$dir" && docker run --rm img)"'],
      ["--pids-limit", 'id="$(docker inspect "$x" || docker run -d img)"'],
      ["--pids-limit", "unknown-tool docker run img"], ["--pids-limit", "unknown-tool docker container run img"],
      ["mentions", "unknown-tool 'docker run --rm img'"], ["mentions", "unknown-tool 'docker run #{caps} img'"],
      ["mentions", "ruby -I test -e 'system(\"docker run a\")'"], ["mentions", "env -C test ruby -e 'system(\"docker run a\")'"],
      ["mentions", "bundle exec ruby -Ilib -I test -r x -e 'system(\"docker run a\")'"], ["mentions", "ruby -e 'system(\"docker run a\")' test spec"],
      ["mentions", "watch -n 5 ruby -e 'system(\"docker run a\")'"], ["--pids-limit", "hyperfine --prepare='docker run a' ls"],
      ["--pids-limit", "git rebase -x ls -x 'docker run a' main"], ["before the image", "docker run --rm img cmd --help"], ["before the image", "docker run img --help"],
      ["not known", "docker compose run --rm app rspec --help"],
      ["mentions", "ruby -e 'system(\"docker pull a\"); system(\"docker run --privileged a\")'"],
      ["mentions", "ruby -e 'system(\"docker pull -q a && docker run a\")'"], ["mentions", "ruby -e '# in a container\nsystem(\"docker run a\")'"],
      ["mentions", "python3 -c \"os.system('container ls; container run alpine')\""], ["mentions", "python3 -c \"os.system('docker --context x run a')\""],
      ["mentions", "python3 -c \"os.system('docker image build .')\""], ["mentions", "python3 -c \"os.system('docker-compose up')\""],
      ["mentions", "script -q /dev/null bash -lc 'docker image inspect x || docker run x'"], ["--pids-limit", "rtk run 'docker run --rm img'"],
      ["--pids-limit", "hyperfine 'docker run --rm img'"], ["mentions", "ruby -e 'system(\"docker run --rm img\")'"],
      ["--pids-limit", "rtk test docker run --rm img"], ["--pids-limit", "env -C test docker run img"], ["--pids-limit", "xargs -a file docker run img"],
      ["--pids-limit", "~/.orbstack/bin/docker run --rm img"], ["--pids-limit", "$HOME/.orbstack/bin/docker run --rm img"],
      ["privileged", '"$HOME/.orbstack/bin/docker" run --privileged img'], ["--pids-limit", "$(brew --prefix)/bin/docker run --rm img"],
      ["--pids-limit", "../bin/docker run img"], ["--pids-limit", "time ~/.orbstack/bin/docker run img"], ["--pids-limit", "time $HOME/bin/docker run img"],
      ["--pids-limit", "bash -euo pipefail <<'EOF'\ndocker run --rm ruby:3.4 true\nEOF"],
      ["--pids-limit", "unknown-tool /usr/local/bin/docker run img"],
      ["privileged", "docker run #{caps} <&3 --privileged x"],
      ["--pids-limit", "unknown-tool docker create img"], ["not known", "unknown-tool docker build ."],
      ["not known", "unknown-tool docker buildx bake"], ["not known", "unknown-tool docker compose up"],
      ["not known", "unknown-tool docker update x"], ["not known", "unknown-tool docker image load"],
      ["not known", "unknown-tool container system start"],
      ["not known", "container system start"], ["not known", "container system stop"],
      ["not known", "container system property set x y"], ["not known", "container build ."],
      ["not known", "docker build ."], ["not known", "docker image build -t x ."], ["not known", "docker buildx build ."],
      ["not known", "docker buildx inspect --bootstrap"], ["not known", "docker context use x"],
      ["not known", "docker compose up -d"], ["not known", "docker compose run app true"],
      ["not known", "docker compose -f x.yml up"], ["not known", "docker compose -f $(pwd)/x.yml up -d"],
      ["not known", "docker-compose up"], ["not known", "env X=1 docker-compose up"], ["not known", "docker update --pids-limit -1 x"],
      ["not known", "docker container update x"], ["not known", "docker --new-option value run x"]
    ].each do |reason, command|
      it("refuses #{command.inspect}") { expect(refusal(command)).to include(reason) }
    end
  end

  describe "harmless commands" do
    [
      "git status", "ls -la",
      "git commit -m 'Look at the hard limit; sudo and nohup are refused'",
      "git commit -m 'Run the batch in order on one screen'",
      "git commit -m \"$(cat <<'EOF'\nDon't \"use\" sudo (or docker run)\nEOF\n)\"",
      "gh pr create --title x --body 'It fails at startup | docker run is refused'",
      "git commit -F - <<'EOF'\nDon't use sudo here\nnohup is refused\ndocker run needs caps\nEOF",
      'echo "$(git rev-parse HEAD) sudo note"', "python3 - <<'EOF'\nprint('sudo')\nEOF",
      "x=$(ls;)", "(ls;)", "echo look at this", "ag -- --allow-unconfined lib", "git log --grep='docker run'", "ag 'nohup' script",
      "git ls-files | xargs ag batch", "git ls-files | xargs grep -n sudo", "command -v sudo", "which docker", "rtk ag docker .",
      "rtk git log --grep docker", "ulimit -a | head", "ulimit -Hu 2>/dev/null", "ulimit -u && echo ok",
      "cat script/safety/claude-safe", "git diff main -- .claude/settings.json", "git show main:script/safety/claude-safe",
      "cmp a ~/.local/share/reanimator-safety/guard", "sed -n 1,5p .claude/settings.json", "[ -f .claude/settings.json ]",
      "find .claude -type f", "find ~/.claude -name '*.json'", "cd .claude && ls", "cd ~/.claude && ls; cd /tmp && touch x",
      "git worktree remove .claude/worktrees/x", "ls ~/.claude", "ls lib/container spec/container", "cp lib/container run",
      "rtk proxy ag \"def refusal(\" script", "rtk proxy ag \"it's\" README.md", "rtk proxy git commit -m \"Don't trust the snapshot\"",
      "git ls-files | xargs grep -n 'docker run'", "time ag \"docker run\" .", "ag ruby 'docker run' lib", "egrep -rn 'docker run' .", "git rebase -x ls main", "git rebase main", "rtk git commit -m 'Refuse docker run without caps'", "rtk proxy ag 'docker build' .",
      "bundle exec rspec spec/x_spec.rb -e 'docker run'", "git stash push -m 'wip docker run caps'", "git merge main -m 'docker compose up is refused'",
      "sed -i '' 's/docker run/docker create/' README.md", "ruby -e 'puts \"docker ps; a container\"'", "cd .claude && jq . a > /dev/null",
      "open https://example.com", "find . -not -path './.claude/*' -name '*.md' -exec sed -i '' s/a/b/ {} +", "find . ! -path './.claude/*' -exec rm {} +",
      "rsync -a --exclude .claude ./ /tmp/x/", "tar --exclude=.claude -czf /tmp/x.tgz .", "tree -L 2 .claude", "du -sh ~/.claude", "mkdir -p .claude",
      "(cd ~/.claude && ls); touch x", "cd ~/.claude && ls; cd - && touch x", "for x in docker container image system; do echo $x; done",
      "echo ${name%%(*}", "orb config show", "orb status", "bash -euo pipefail script/x.sh sudo ls", "rtk test ls"
    ].each do |command|
      it "lets #{command.inspect} through" do
        expect(refusal(command)).to be_nil
      end
    end

    it "lets everyday commands through without claude-safe too" do
      ["git status", "ls -la", "git commit -m 'Look at the hard limit; sudo is refused'", "cat .claude/settings.json", "echo it's\\ fine\\'"].each do |command|
        expect(refusal(command, hard_limit: Process::RLIM_INFINITY)).to be_nil, command
      end
    end
  end

  # Run the way Claude Code runs it: by path, through the shebang.
  describe "as a process" do
    define_method(:run_guard) do |stdin, *command, **env|
      command = [guard_path] if command.empty?
      _out, err, status = Open3.capture3(env.transform_keys(&:to_s), *command, stdin_data: stdin)
      [status.exitstatus, err]
    end

    it "exits 0 to allow and 2 to block, saying why" do
      expect(run_guard({tool_input: {command: "git status"}}.to_json)).to eq([0, ""])
      status, err = run_guard({tool_input: {command: "sudo ls"}}.to_json)
      expect(status).to eq(2)
      expect(err).to include("root lifts every limit")
    end

    it "reads UTF-8 whatever the locale" do
      expect(run_guard({tool_input: {command: "echo é"}}.to_json, LC_ALL: "C").first).to eq(0)
    end

    # The Ruby a session without a version manager on its PATH finds.
    it "works with macOS's own Ruby", if: File.executable?("/usr/bin/ruby") && RUBY_PLATFORM.include?("darwin") do
      clean = {RUBYOPT: nil, RUBYLIB: nil, GEM_HOME: nil, GEM_PATH: nil}
      {"git status" => 0, "sudo ls" => 2, "docker run #{caps} x" => 0, 'x="$(docker run x)"' => 2, "find . -exec rm x +" => 0,
       "cat <<E | bash\nsudo ls\nE" => 2}.each do |command, expected|
        expect(run_guard({tool_input: {command: command}}.to_json, "/usr/bin/ruby", guard_path, **clean).first).to eq(expected), command
      end
    end

    ["", {tool_input: {command: "(" * 100_000}}.to_json, "not json", "null", "[1]", "{}", '{"tool_input":{}}', '{"tool_input":"x"}', '{"tool_input":["x"]}',
      '{"tool_input":5}', '{"tool_input":{"command":5}}', "\xFF\xFE"].each do |input|
      it "blocks input it cannot judge: #{input.inspect[0, 60]}" do
        expect(run_guard(input).first).to eq(2)
      end
    end
  end
end
