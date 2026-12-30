# frozen_string_literal: true

module Reanimator
  # The first steps of the `revive` loop: does the project work as it is, and
  # if not, does a remedy that needs no judgement bring it back? An agent is
  # only for what is left (ADR-015).
  class Revival
    attr_reader :attempts, :changed
    # @return [Hash{String=>String}] the changed lockfiles, as the last
    #   attempt left them
    attr_reader :lockfiles

    def initialize(workbench, ecosystem)
      @workbench = workbench
      @ecosystem = ecosystem
      @attempts = []
      @changed = []
      @lockfiles = {}
    end

    # @return [self]
    def run
      try("as it is")
      try("with its dependencies updated", prepare: @ecosystem.update) unless attempts.last.passed?
      self
    end

    # @return [Symbol] :works, :remedied, or :broken
    def verdict
      return :broken unless attempts.last.passed?

      (attempts.size == 1) ? :works : :remedied
    end

    # The line that says most about why the last attempt stopped.
    def reason
      lines = Printable.text(attempts.last.output).lines.map(&:strip).reject(&:empty?)
      lines.find { |line| line.match?(/\b[A-Z]\w*Error\b|\berror(\[\w+\])?:|cannot load such file/i) } || lines.last
    end

    private

    def try(name, **options)
      attempts << @workbench.attempt(name, **options) { |copy| note(copy) }
    end

    def note(copy)
      @changed = differing(copy)
      @lockfiles = @changed.to_h { |file| [file, File.binread(File.join(copy, file))] }
    end

    # The lockfiles the project keeps that this changed. One it does not keep
    # is only what installing left behind.
    def differing(copy)
      @ecosystem.lockfiles.select do |file|
        before, after = [@workbench.source, copy].map { |place| File.join(place, file) }
        File.file?(before) && File.file?(after) && File.binread(before) != File.binread(after)
      end
    end
  end
end
