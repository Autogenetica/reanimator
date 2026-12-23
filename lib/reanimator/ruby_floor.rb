# frozen_string_literal: true

module Reanimator
  # The lowest Ruby a contract's repository declares it supports, as
  # major.minor - what Apple `container` confinement picks its pinned
  # toolchain image by (ADR-010 decision 6). Read the way
  # {Evaluators::SupportMatrix} reads the floor: the lowest version any
  # declared requirement admits. A floor that cannot be read - any
  # requirement of it - is no floor, and then no image is chosen.
  module RubyFloor
    FLOOR_OPERATORS = %w[>= > ~> =].freeze
    NO_FLOOR = Gem::Version.new("1")

    module_function

    # @param discovery [DiscoveryResult]
    # @return [String, nil]
    def of(discovery)
      return if discovery[:supported_ruby_unreadable]

      declared = discovery[:supported_ruby]
      floor = Array(declared&.value).flat_map { |requirement| bounds(requirement) }.select { |v| v >= NO_FLOOR }.min
      floor && [*floor.segments, 0].first(2).join(".")
    rescue Gem::Requirement::BadRequirementError
      nil
    end

    def bounds(requirement)
      Gem::Requirement.new(requirement).requirements
        .filter_map { |operator, version| version if FLOOR_OPERATORS.include?(operator) }
    end
  end
end
