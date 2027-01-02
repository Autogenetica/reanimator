# frozen_string_literal: true

module Reanimator
  # Runs one of the user's own programs - git, gh, an agent - with text in and
  # text out, a time limit, a limit on what it prints, and no survivor.
  module Tool
    Result = Struct.new(:out, :err, :success, :timed_out, :code) do
      def success? = success
    end

    LIMIT = 20_000_000

    module_function

    # @param argv [Array<String>]
    # @param env [Hash] changes to the environment; nil removes a name
    def run(*argv, input: "", env: {}, chdir: Dir.pwd, seconds: 120, limit: LIMIT)
      in_read, in_write = IO.pipe
      out_read, out_write = IO.pipe
      err_read, err_write = IO.pipe
      pid = Process.spawn(env, *argv, in: in_read, out: out_write, err: err_write, chdir: chdir, pgroup: true, close_others: true)
      [in_read, out_write, err_write].each(&:close)
      feeder = Thread.new { feed(in_write, input) }
      readers = [out_read, err_read].map { |io| Thread.new { take(io, limit) } }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      status = nil
      pause = 0.001
      until (status = Process.wait2(pid, Process::WNOHANG)&.last)
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        # Most of what is asked ends at once, and some of it takes minutes.
        sleep pause
        pause = [pause * 1.5, 0.05].min
      end
      timed_out = status.nil?
      finish(pid, timed_out)
      Result.new(*readers.map { |reader| reader.join(5) ? reader.value : "" }, !timed_out && status.success?, timed_out, status&.exitstatus)
    rescue Errno::ENOENT, Errno::EACCES => e
      Result.new("", e.message, false, false)
    ensure
      finish(pid, true) if pid && status.nil? && !timed_out
      feeder&.kill
      readers&.each(&:kill)
      [in_read, in_write, out_read, out_write, err_read, err_write].each { |io| io&.close unless io&.closed? }
    end

    # Ends what is left of its process group, and the program itself if it
    # did not end.
    def finish(pid, running)
      begin
        Process.kill(:KILL, -pid)
      rescue SystemCallError
        nil
      end
      Process.wait(pid) if running
    rescue Errno::ECHILD
      nil
    end

    def feed(io, text)
      io.write(text)
    rescue SystemCallError, IOError
      nil
    ensure
      io.close unless io.closed?
    end

    # Of more than the limit, the beginning and the end: what a program says
    # last is often what it is about.
    def take(io, limit)
      head = +"".b
      tail = +"".b
      while (chunk = io.readpartial(65_536))
        room = [limit / 2 - head.bytesize, 0].max
        head << chunk.byteslice(0, room)
        tail << chunk.byteslice(room..).to_s
        (tail = tail.byteslice(-limit / 2, limit / 2)) && (cut = true) if tail.bytesize > limit
      end
    rescue IOError # its end, or this one's
      (cut ? "#{head}\n[... left out ...]\n#{tail}" : head + tail).force_encoding(Encoding::UTF_8).scrub
    end
    private_class_method :finish, :feed, :take
  end
end
