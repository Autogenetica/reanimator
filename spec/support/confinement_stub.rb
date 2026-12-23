# frozen_string_literal: true

# Stands in for the host's confinement probe, so specs can pin what happens
# when confinement is proven, or not, on any machine. The real probe is
# exercised by the Linux-only examples in confinement_spec.rb.
module ConfinementStub
  # A backend that "confines" by running the command behind a given prefix,
  # recording each call so a spec can see what it was asked to hold.
  class FakeBackend
    attr_reader :calls

    # starts - whether the stand-in announces that the check started, as a
    # real backend does once its setup is done; false stands in for a setup
    # that failed before the check could run.
    def initialize(prefix, starts: true)
      @prefix = prefix
      @starts = starts
      @calls = []
    end

    def description = "confined to its workspace by a stand-in backend"

    def reaches?(_path, _origin, secrets:) = true

    def prefix(**plan)
      @calls << plan
      inner = @prefix.respond_to?(:call) ? @prefix.call(**plan) : @prefix
      return inner unless @starts

      ["sh", "-c", 'printf "%s\n" "$0"; exec "$@"', Reanimator::Confinement.started_line(plan.fetch(:nonce)), *inner]
    end
  end

  # A stand-in for Apple container: denies the network itself, cannot
  # hold checks that need gems, tears down what it started.
  class HoldingBackend < FakeBackend
    attr_reader :torn_down

    def initialize(prefix, kept: true, starts: true)
      super(prefix, starts: starts)
      @kept = kept
      @torn_down = 0
    end

    def network_denial = "network egress denied: the stand-in VM has no network"

    def unsupported(command, **) = command.include?("bundle") ? "it needs gems" : nil

    def launch(env:, **plan)
      Reanimator::ExecutionBoundary::Launch.new(prefix: prefix(**plan), env: env,
        teardown: -> { (@torn_down += 1) && @kept })
    end

    def describe_limits(_limits) = "limits as the stand-in holds them"

    def elsewhere = "in the stand-in VM, which may be why"

    def lost(_outcome) = nil

    def unmet(outcome) = outcome.output.include?("GemNotFound") ? "it lacked its gems" : nil
  end

  # Confinement proven, by a backend that prefixes commands with `prefix`.
  def confine_with(prefix = [], starts: true)
    backend = FakeBackend.new(prefix, starts: starts)
    allow(Reanimator::Confinement).to receive(:proof)
      .and_return(Reanimator::Confinement::Proof.new(backend: backend))
    backend
  end

  # Confinement unproven, for the given reason.
  def unconfinable(reason = "no namespaces in this spec")
    allow(Reanimator::Confinement).to receive(:proof)
      .and_return(Reanimator::Confinement::Proof.new(failure: reason))
  end
end

RSpec.configure { |config| config.include ConfinementStub }
