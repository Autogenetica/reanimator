# frozen_string_literal: true

require "rbconfig"

module Reanimator
  # Asks the kernel to SIGKILL the calling process when its parent dies
  # (Linux prctl PR_SET_PDEATHSIG), so a command does not outlive a
  # Reanimator that was killed outright - SIGKILL runs no Ruby code, so
  # nothing else could end it. Set in the forked child before exec; it
  # survives exec. A confined command's first process is `unshare
  # --kill-child`, whose death ends its whole PID namespace, so the whole
  # confined check ends with it. An unconfined command's own children are
  # not covered; the report says so.
  #
  # Used from the thread that forks: the kernel ties the signal to the
  # parent *thread*, and BoundedCommand runs on the caller's thread.
  module ParentDeath
    # prctl's system call number per architecture.
    NUMBERS = {
      "x86_64" => 157, "aarch64" => 167, "riscv64" => 167, "i386" => 172, "i686" => 172,
      "ppc64le" => 171, "s390x" => 172
    }.freeze
    PR_SET_PDEATHSIG = 1
    PR_GET_PDEATHSIG = 2
    SIGKILL = 9

    module_function

    def number
      return unless RUBY_PLATFORM.include?("linux") && Kernel.respond_to?(:syscall, true)

      NUMBERS[RbConfig::CONFIG["host_cpu"]]
    end

    # In the child: die with the parent, and if the parent is already gone
    # (it died before the request took effect), die now.
    # @return [Boolean] whether the kernel took the request
    def kill_me_with(parent)
      return false unless number

      Kernel.send(:syscall, number, PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0)
      Process.kill(:KILL, Process.pid) if Process.ppid != parent
      true
    rescue SystemCallError, NotImplementedError
      false
    end
  end
end
