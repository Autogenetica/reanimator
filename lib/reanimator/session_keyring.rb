# frozen_string_literal: true

require "rbconfig"

module Reanimator
  # The kernel keyring a process's session shares (Linux keyctl). Keys a user
  # adds to it - `keyctl add user token ... @s`, or what a login or an agent
  # put there - are readable by every process in the session, so an executed
  # check leaves it and joins a new, empty, anonymous one before it starts.
  #
  # Done with the keyctl system call itself, so no keyutils binary is needed.
  # Where the kernel refuses keyctl altogether (Docker's default seccomp
  # profile does), the check is refused it too, which keeps the keys out of
  # reach just the same; the confinement probe proves one or the other.
  module SessionKeyring
    # keyctl's system call number per architecture.
    NUMBERS = {
      "x86_64" => 250, "aarch64" => 219, "riscv64" => 219, "i386" => 288, "i686" => 288,
      "ppc64le" => 270, "s390x" => 280
    }.freeze
    GET_KEYRING_ID = 0
    JOIN_SESSION_KEYRING = 1
    SESSION = -3

    module_function

    def number
      return unless RUBY_PLATFORM.include?("linux") && Kernel.respond_to?(:syscall, true)

      NUMBERS[RbConfig::CONFIG["host_cpu"]]
    end

    # The serial of this process's session keyring, or why there is none to
    # read: nil off Linux, or the error the kernel answered with.
    def current
      return unless number

      Kernel.send(:syscall, number, GET_KEYRING_ID, SESSION, 0)
    rescue SystemCallError, NotImplementedError => e
      e.class
    end

    # Joins a new anonymous session keyring; false where that is not possible.
    def leave
      return false unless number

      Kernel.send(:syscall, number, JOIN_SESSION_KEYRING, 0)
      true
    rescue SystemCallError, NotImplementedError
      false
    end
  end
end
