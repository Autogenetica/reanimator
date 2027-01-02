# frozen_string_literal: true

module Reanimator
  # Lets a signal end the work at once, and its cleaning up not at all: one
  # that comes after {#hold} is obeyed when the block is done.
  class HeldSignals
    NAMES = %w[INT TERM HUP].freeze

    # @yieldparam signals [HeldSignals]
    def self.during
      signals = new
      before = NAMES.to_h { |name| [name, trap(name) { signals.receive(name) }] }
      before.select { |_, action| action == "IGNORE" }.each { |name, action| trap(name, action) }
      yield signals
    ensure
      before&.each { |name, action| trap(name, action || "DEFAULT") }
      signals&.obey
    end

    def hold = @holding = true

    def receive(name) = @holding ? @held = name : stop(name)

    def obey = @held && stop(@held)

    private

    def stop(name) = raise((name == "INT") ? Interrupt.new : SignalException.new(name))
  end
end
