# frozen_string_literal: true

RSpec.describe Reanimator::BoundedCommand do
  it "captures output and succeeds on exit 0" do
    result = described_class.run("echo hello", chdir: Dir.pwd, timeout: 10)
    expect(result).to be_success
    expect(result.output).to include("hello")
  end

  it "runs the shell behind an argv prefix when given one" do
    result = described_class.run('echo "$WRAPPED"', chdir: Dir.pwd, timeout: 10, prefix: %w[env WRAPPED=yes])
    expect(result).to be_success
    expect(result.output).to include("yes")
  end

  it "treats a nonzero exit as failure" do
    result = described_class.run("exit 3", chdir: Dir.pwd, timeout: 10)
    expect(result).not_to be_success
    expect(result).not_to be_timed_out
  end

  it "caps captured output so a flood cannot exhaust memory" do
    result = described_class.run("yes | head -c 3000000", chdir: Dir.pwd, timeout: 20)
    expect(result).to be_success
    expect(result.output.bytesize).to be <= (1 << 20) + 64
    expect(result.output).to include("truncated")
  end

  it "bounds a hanging command and does not wait for it" do
    result = described_class.run("sleep 30", chdir: Dir.pwd, timeout: 1)
    expect(result).to be_timed_out
    expect(result).not_to be_success
    expect(result.duration).to be < 10
  end

  it "terminates the whole process group so a spawned child cannot outlive the bound" do
    require "tmpdir"
    Dir.mktmpdir do |dir|
      sentinel = File.join(dir, "child-survived")
      # `sh` waits on the sleep (foreground), so the 1s bound fires while the
      # child is alive. Killing only `sh` would orphan the sleep and let it
      # touch the sentinel at +3s; a process-group kill stops the child too.
      result = described_class.run("sleep 3 && touch #{sentinel}", chdir: dir, timeout: 1)
      expect(result).to be_timed_out
      Kernel.sleep(4)
      expect(File.exist?(sentinel)).to be(false)
    end
  end

  # Review of #33: a check that kept the invoking terminal could open
  # /dev/tty and push keystrokes (TIOCSTI) that the user's shell ran after
  # Reanimator exited. Every command now starts a session of its own.
  describe "the terminal Reanimator runs in" do
    def under_a_terminal(command)
      require "pty"
      script = "require 'reanimator'; print Reanimator::BoundedCommand.run(#{command.inspect}, chdir: Dir.pwd, timeout: 10).output"
      output = +""
      PTY.spawn(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script) do |reader, _writer, pid|
        begin
          reader.each_line { |line| output << line }
        rescue Errno::EIO
          # the terminal closed: the child is done
        end
        Process.wait(pid)
      end
      output
    end

    it "is out of reach: the command cannot open it" do
      expect(under_a_terminal("(: < /dev/tty) 2>/dev/null && echo TTY-OPEN || echo NO-TTY")).to include("NO-TTY")
    end

    it "is not the command's input either" do
      expect(under_a_terminal("test -t 0 && echo STDIN-TTY || echo STDIN-NOT-TTY")).to include("STDIN-NOT-TTY")
    end
  end

  it "starts each command as the leader of a session of its own" do
    result = described_class.run(%(echo "$$"; ruby -e 'puts Process.getsid'), chdir: Dir.pwd, timeout: 10)
    shell, session = result.output.split

    expect(session).to eq(shell)
  end

  # Review of #33, round 2: a descriptor Reanimator inherited without
  # close-on-exec (`exec 7>>file` in the shell that started it) reached the
  # check, which wrote through it outside its copy.
  it "gives the command no descriptor but its input and output" do
    File.open(File::NULL, "w") do |held|
      held.close_on_exec = false
      fd = held.fileno
      result = described_class.run("{ echo leak >&#{fd}; } 2>/dev/null && echo FD-OPEN || echo FD-CLOSED", chdir: Dir.pwd, timeout: 10)

      expect(result.output).to include("FD-CLOSED")
    end
  end

  # Review of #33, round 2: on macOS a check that exited zero left a
  # background process that wrote after Reanimator had finished.
  it "ends what the command left running in its group once it exits, not only on timeout" do
    require "tmpdir"
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "survived")
      result = described_class.run("(sleep 1; touch #{marker}) >/dev/null 2>&1 & echo started", chdir: dir, timeout: 10)
      expect(result).to be_success
      Kernel.sleep(2)
      expect(File.exist?(marker)).to be(false)
    end
  end

  it "starts the command in a session keyring of its own where the kernel offers one" do
    parent = Reanimator::SessionKeyring.current
    skip "no session keyring to compare here (#{parent.inspect})" unless parent.is_a?(Integer)

    result = described_class.run(%(ruby -e 'p syscall(#{Reanimator::SessionKeyring.number}, 0, -3, 0)'), chdir: Dir.pwd, timeout: 10)
    expect(result.output.strip).not_to eq(parent.to_s)
  end

  # Review of #33, round 3: Ctrl-C or SIGTERM to Reanimator left the
  # command running unbounded, its workspace deleted underneath it.
  %w[INT TERM].each do |signal|
    it "ends the command when Reanimator is stopped by SIG#{signal}" do
      require "tmpdir"
      Dir.mktmpdir do |dir|
        marker = File.join(dir, "late")
        # In the background, so the parent-death signal - which ends only
        # the command's shell - cannot be what stops it.
        script = "require 'reanimator'; Reanimator::BoundedCommand.run('(sleep 2; touch #{marker}) & wait', chdir: #{dir.inspect}, timeout: 60)"
        pid = Process.spawn(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script, err: File::NULL)
        Kernel.sleep(1)
        Process.kill(signal, pid)
        Process.wait(pid)
        Kernel.sleep(2.5)

        expect(File.exist?(marker)).to be(false)
      end
    end
  end

  # Review of #33, round 4: nothing pinned that the group is ended, and the
  # exception goes on, when the run is interrupted in the same process.
  it "ends the command's group when the run is interrupted, and lets the interruption go on" do
    require "tmpdir"
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "late")
      runner = Thread.new { described_class.run("(sleep 2; touch #{marker}) & wait", chdir: dir, timeout: 60) }
      Kernel.sleep(1)
      runner.raise(Interrupt)

      expect { runner.join }.to raise_error(Interrupt)
      Kernel.sleep(2.5)
      expect(File.exist?(marker)).to be(false)
    end
  end

  it "keeps what a command printed before it timed out" do
    result = described_class.run("echo early; sleep 30", chdir: Dir.pwd, timeout: 1)

    expect(result).to be_timed_out
    expect(result.output).to include("early")
  end
end
