# frozen_string_literal: true

module Reanimator
  # What was found by walking a checkout, kept for the length of one run. A
  # checkout is searched for configs, repositories and links when it is copied
  # and again when each check is confined, and a large one takes seconds.
  #
  # Only names are kept, never what a file holds, and only for the checkout
  # named: no confined check can change it. A copy, which a check does change,
  # is walked each time.
  module Walk
    # Kept per thread, so that a run ending in one leaves nothing in another.
    KEPT = :reanimator_walk

    module_function

    # @param checkout [String]
    def remember(checkout)
      outer = Thread.current[KEPT]
      given = File.expand_path(checkout)
      Thread.current[KEPT] = [given, Git.real(given)].compact.to_h { |name| [name, {}] }
      yield
    ensure
      Thread.current[KEPT] = outer
    end

    # @yieldreturn [Array<String>] what this search of the tree finds
    def fetch(root, *search)
      kept = Thread.current[KEPT]&.fetch(root, nil)
      return yield unless kept

      (kept[search] ||= yield.freeze).dup
    end
  end
end
