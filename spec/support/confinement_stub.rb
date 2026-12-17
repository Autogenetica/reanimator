# frozen_string_literal: true

# Stands in for the host's confinement probe, so specs can pin what happens
# when confinement is proven, or not, on any machine. The real probe is
# exercised by the Linux-only examples in confinement_spec.rb.
module ConfinementStub
  # A backend that "confines" by running the command behind a given prefix,
  # recording each call so a spec can see what it was asked to hold.
  class FakeBackend
    attr_reader :calls

    def initialize(prefix)
      @prefix = prefix
      @calls = []
    end

    def description = "confined to its workspace by a stand-in backend"

    def prefix(**plan)
      @calls << plan
      @prefix.respond_to?(:call) ? @prefix.call(**plan) : @prefix
    end
  end

  # Confinement proven, by a backend that prefixes commands with `prefix`.
  def confine_with(prefix = [])
    backend = FakeBackend.new(prefix)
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
