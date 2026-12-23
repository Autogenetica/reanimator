# frozen_string_literal: true

require "timeout"

module Reanimator
  # Runs a single shell command under a hard wall-clock bound and captures its
  # combined output (specification section 12: bounded attempts, time, and
  # paths). Baselines are bounded by construction - a check that hangs is a
  # failed check, never an unbounded wait. The command runs through `sh -c` so
  # discovered commands with globs (for example `gem build *.gemspec`) behave as
  # they do in CI.
  #
  # The child is started as the leader of a new session - and so of a new
  # process group - and, on timeout, the *entire group* is signalled - not
  # just the `sh` parent - so a spawned grandchild (the actual test or build
  # process) cannot outlive the bound. The new session also takes away the
  # terminal Reanimator was started from: a command that kept it could open
  # /dev/tty and push keystrokes (TIOCSTI) for the user's shell to run once
  # Reanimator exits (the bubblewrap --new-session fix, CVE-2017-5226). Its
  # input is /dev/null, every other descriptor Reanimator holds is closed (one
  # inherited without close-on-exec would otherwise reach the command, a
  # file or terminal outside its copy), and on Linux it joins a session
  # keyring of its own ({SessionKeyring}). Once the command exits, whatever
  # it left running in its process group is ended too, not only on timeout,
  # and so is the command itself if Reanimator is interrupted (Ctrl-C no
  # longer reaches a command in its own session) or, on Linux, killed
  # outright ({ParentDeath}).
  #
  # An optional argv prefix wraps the shell - {EgressControl} and
  # {Confinement} use it to run the command inside namespaces. An optional
  # environment replaces the inherited one entirely ({CheckEnvironment}), and
  # rlimits bound what each process may use ({ResourceLimits}).
  module BoundedCommand
    # Cap on captured output so a runaway producer cannot exhaust memory before
    # the time bound fires. The pipe is still drained past the cap so the child
    # never blocks on a full pipe; only accumulation stops.
    MAX_OUTPUT_BYTES = 1 << 20 # 1 MiB
    # Ends output that was cut at that cap.
    TRUNCATED = "\n...[output truncated]"
    READ_CHUNK = 16_384

    # started - for a confined command, whether its confinement reported the
    # command started (nil when not confined); see {ExecutionBoundary}.
    # refused - why the boundary did not run it, or why what it did proves
    # nothing (nil when it ran and its result stands).
    Result = Struct.new(:success, :output, :duration, :timed_out, :exit_code, :signal, :started, :nonce, :refused) do
      def success? = success
      def timed_out? = timed_out
    end

    module_function

    # @param command [String]
    # @param chdir [String]
    # @param timeout [Integer] seconds
    # @param prefix [Array<String>] argv run in front of `sh -c`
    # @param env [Hash, nil] the whole environment, or nil to inherit
    # @param rlimits [Hash] Process.spawn rlimit options
    # @return [Result]
    def run(command, chdir:, timeout:, prefix: [], env: nil, rlimits: {})
      started = clock
      out_and_err, wait_thread = start([*(env ? [env] : []), *prefix, "sh", "-c", command],
        chdir: chdir, unsetenv_others: !env.nil?, **rlimits)
      out_and_err.binmode

      output = +"".b
      truncated = false
      timed_out = false
      begin
        Timeout.timeout(timeout) do
          # readpartial returns what has arrived, so a command that times
          # out keeps what it printed before the bound.
          loop do
            chunk = out_and_err.readpartial(READ_CHUNK)
            room = MAX_OUTPUT_BYTES - output.bytesize
            output << chunk.byteslice(0, room) if room.positive?
            truncated ||= chunk.bytesize > room # keep draining, stop accumulating
          end
        rescue EOFError
          # the command, and everything holding its output, is done
        end
        wait_thread.join
        kill_group(wait_thread.pid) # what it left behind in its group
      rescue Timeout::Error
        timed_out = true
        kill_group(wait_thread.pid)
        wait_thread.join # reap the terminated leader
      rescue Exception # standard:disable Lint/RescueException - Ctrl-C or SIGTERM must not leave the command running
        kill_group(wait_thread.pid)
        raise
      ensure
        out_and_err.close
      end

      output << TRUNCATED if truncated

      status = wait_thread.value
      Result.new(
        success: !timed_out && status&.success?,
        exit_code: status&.exitstatus,
        signal: status&.termsig && Signal.signame(status.termsig),
        # Command output is untrusted bytes; present it as scrubbed UTF-8 so
        # callers' string operations never raise.
        output: output.force_encoding("UTF-8").scrub,
        duration: (clock - started).round(2),
        timed_out: timed_out
      )
    end

    # Forks, makes the child a session leader with no terminal, and execs
    # argv in it with output to a pipe. Ruby's spawn offers a new process
    # group but not a new session, hence the fork.
    # @return [Array(IO, Thread)] the output pipe and the child's waiter
    def start(argv, **options)
      reader, writer = IO.pipe
      parent = Process.pid
      pid = Process.fork do
        reader.close
        Process.setsid
        ParentDeath.kill_me_with(parent)
        SessionKeyring.leave
        exec(*argv, in: File::NULL, out: writer, err: writer, close_others: true, **options)
      rescue Exception => e # standard:disable Lint/RescueException - the child must end here, and say why
        writer.write("reanimator: could not start the command: #{e.message}\n")
        exit!(127)
      end
      writer.close
      [reader, Process.detach(pid)]
    end

    # Signals the whole process group led by pid (the negative-pid form), so
    # every process the command spawned is terminated together.
    def kill_group(pid)
      Process.kill("TERM", -pid)
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH, Errno::EPERM
      # Already gone; nothing to clean up.
    end

    # Monotonic clock so a system time change cannot skew a duration.
    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
