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
end
