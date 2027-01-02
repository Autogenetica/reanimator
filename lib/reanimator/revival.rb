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
      lines = Printable.text(attempts.last.output).lines.map(&:strip).reject { |line| line.empty? || line.include?("A complete log of this run") }
      lines.find { |line| line.match?(/\b[A-Z]\w*Error\b|\berror(\[\w+\])?:|cannot load such file/i) } || lines.last
    end

    private

    def try(name, **options)
      attempts << @workbench.attempt(name, **options)
      note(attempts.last.lockfiles.to_h)
    end

    # The lockfiles the project keeps that this changed. One it does not keep
    # is only what installing left behind.
    def note(locked)
      source = ProjectFiles.new(@workbench.source)
      @lockfiles = locked.reject { |file, content| source.text(file) == content }
      @changed = @lockfiles.keys
    end
  end
end
