# frozen_string_literal: true

module Reanimator
  # A single statement that must remain true for a repository, together with
  # how it is proven (specification section 09). The acting agent may attempt
  # the work but may never grade itself, so a criterion names an *evaluator*
  # rather than trusting a self-reported result.
  class AcceptanceCriterion
    # Effect on review and autonomy. Changes to verifier definitions, security
    # posture, protected paths, or merge authority are :elevated and receive
    # extra scrutiny even when technically allowed.
    RISK_CLASSES = %i[low normal elevated].freeze

    # @return [Symbol] stable identity used in reports and history
    attr_reader :id
    # @return [String] human-readable statement of what must remain true
    attr_reader :claim
    # @return [Symbol] native evaluator name, GitHub check, or :command
    attr_reader :evaluator
    # @return [String, nil] the command to run when evaluator is :command
    attr_reader :run
    # @return [String, nil] target for evaluators that need one (e.g. /up)
    attr_reader :target

    # What a documentation check without a target looks for.
    DEFAULT_DOCUMENT = "README"

    # What the evaluator inspects, whether the target says so or it is the
    # evaluator's own default; nil for one that reads no target.
    # @return [String, nil]
    def inspected
      case evaluator
      when :documentation_check then Printable.text(target || DEFAULT_DOCUMENT)
      when :security_evidence, :http_smoke then Printable.text(target)
      end
    end
    # @return [Boolean] whether failure blocks advancement
    attr_reader :required
    # @return [Hash] supported environment, paths, services, or family scope
    attr_reader :scope
    # @return [String, nil] how recently evidence must have been produced
    attr_reader :freshness
    # @return [String] who may change or waive the criterion
    attr_reader :owner
    # @return [Symbol] one of {RISK_CLASSES}
    attr_reader :risk_class
    # @return [Provenance, nil] where this criterion came from, when discovered
    attr_reader :provenance

    def initialize(id:, claim:, evaluator:, run: nil, target: nil, required: true,
      scope: {}, freshness: nil, owner: "repository", risk_class: :normal, provenance: nil, runs_code: true)
      @id = id.to_sym
      @claim = Printable.line(claim)
      @evaluator = evaluator.to_sym
      @run = run
      @target = target
      @required = required
      @scope = scope
      @freshness = freshness
      @owner = owner
      @risk_class = risk_class.to_sym
      @runs_code = runs_code
      unless RISK_CLASSES.include?(@risk_class)
        raise UnknownError, "Unknown risk class #{risk_class.inspect}. Known: #{RISK_CLASSES.join(", ")}."
      end
      @provenance = provenance
    end

    def required? = @required

    # Evaluators that run the code: a command, or a request to the running
    # service. The rest inspect files and history - a README, a CI matrix, a
    # security policy, the git log - which shows the repository is kept, not
    # that the code works. An allowlist, so an evaluator added later earns
    # nothing until someone decides it exercises the code (ADR-013).
    EXERCISING_EVALUATORS = %i[command http_smoke].freeze

    # Whether this check runs the code, and so can earn Alive (ADR-013): its
    # evaluator runs something, and what it runs is the code. A profile marks
    # the commands that only resolve, lint, build assets for or package it -
    # `bundle check`, `standardrb`, `yarn build`, `gem build` - with
    # runs_code: false, and an owner check reusing one of their ids keeps the
    # mark. Any other command the owner declares counts.
    def exercises_the_code? = @runs_code && EXERCISING_EVALUATORS.include?(evaluator.to_sym)

    # False for a command that resolves, lints or packages the code without
    # running it. Set by profiles, and carried to an owner check that reuses
    # such an id (CriteriaStack); not part of the contract's serialized form.
    def runs_code? = @runs_code

    # Verifier and contract-touching criteria carry elevated risk by policy.
    def elevated? = risk_class == :elevated

    def to_h
      {
        id: id,
        claim: claim,
        evaluator: evaluator,
        run: run,
        target: target,
        required: required,
        scope: scope,
        freshness: freshness,
        owner: owner,
        risk_class: risk_class
      }.compact
    end
  end
end
