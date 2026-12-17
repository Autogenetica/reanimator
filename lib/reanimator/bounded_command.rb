# frozen_string_literal: true

require "open3"
require "timeout"

module Reanimator
  # Runs a single shell command under a hard wall-clock bound and captures its
  # combined output (specification section 12: bounded attempts, time, and
  # paths). Baselines are bounded by construction - a check that hangs is a
  # failed check, never an unbounded wait. The command runs through `sh -c` so
  # discovered commands with globs (for example `gem build *.gemspec`) behave as
  # they do in CI.
  #
  # The child is started as its own process-group leader and, on timeout, the
  # *entire group* is signalled - not just the `sh` parent - so a spawned
  # grandchild (the actual test or build process) cannot outlive the bound.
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
    READ_CHUNK = 16_384

    Result = Struct.new(:success, :output, :duration, :timed_out, :exit_code, :signal) do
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
      spawn = env ? [env, *prefix] : prefix
      options = {chdir: chdir, pgroup: true, unsetenv_others: !env.nil?, **rlimits}
      stdin, out_and_err, wait_thread = Open3.popen2e(*spawn, "sh", "-c", command, **options)
      stdin.close
      out_and_err.binmode

      output = +"".b
      truncated = false
      timed_out = false
      begin
        Timeout.timeout(timeout) do
          while (chunk = out_and_err.read(READ_CHUNK))
            if output.bytesize < MAX_OUTPUT_BYTES
              output << chunk
            else
              truncated = true # keep draining, stop accumulating
            end
          end
        end
        wait_thread.join
      rescue Timeout::Error
        timed_out = true
        kill_group(wait_thread.pid)
        wait_thread.join # reap the terminated leader
      ensure
        out_and_err.close
      end

      output << "\n...[output truncated]" if truncated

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
