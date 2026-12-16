# frozen_string_literal: true

module Reanimator
  # Runs a block in a forked child and passes its result back, so work that
  # could exhaust the stack or hang on a repository's files - parsing them,
  # chiefly - takes only the child down with it (ADR-011).
  module ChildProcess
    module_function

    # The block's result, computed in a forked child and passed back, or nil
    # when the child did not finish - or did not finish within `seconds`, when
    # it is stopped so that nothing a file holds can hang the run. Raises what
    # Process.fork raises when no child can be had; callers decide whether to
    # do the work in-process instead.
    def result(seconds:)
      reader, writer = IO.pipe
      pid = Process.fork do
        reader.close
        begin
          writer.binmode.write(Marshal.dump(yield))
          writer.close
          exit!(true)
        rescue Exception # standard:disable Lint/RescueException - the child must end here, quietly
          exit!(false) # neither a backtrace nor the parent's at_exit hooks
        end
      end
      writer.close
      return unless reader.wait_readable(seconds)

      data = reader.binmode.read
      Process.wait(pid)
      pid = nil
      Marshal.load(data) if $?.success? && !data.empty? # standard:disable Security/MarshalLoad
    ensure
      reader&.close
      writer&.close unless writer&.closed?
      # A child still running - out of time, or its parent interrupted - is
      # stopped and reaped, never left holding the run's output open.
      if pid
        Process.kill(:KILL, pid) rescue nil # standard:disable Style/RescueModifier
        Process.wait(pid) rescue nil # standard:disable Style/RescueModifier
      end
    end

    # Every node in a Prism tree, in source order, walked without recursion
    # so that deep nesting cannot exhaust the stack.
    def nodes(tree)
      found, pending = [], [tree]
      while (node = pending.pop)
        found << node
        pending.concat(node.compact_child_nodes.reverse)
      end
      found
    end
  end
end
