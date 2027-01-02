# frozen_string_literal: true

module Reanimator
  # What an owner can want for a project, and the loops that carry it out
  # (ADR-015). A path is a choice; the lifecycle intent, and so the contract,
  # follows from it.
  class CarePath
    attr_reader :key, :title, :loops, :intent

    def initialize(key:, title:, loops:, intent:)
      @key = key
      @title = title
      @loops = loops
      @intent = intent
      freeze
    end

    ALL = [
      new(key: :revive, title: "Bring it back to active development", loops: %i[revive modernise secure docs backlog compare release], intent: :maintain),
      new(key: :keep, title: "Keep it working, nothing new", loops: %i[watch revive secure update], intent: :monitor),
      new(key: :secure, title: "Keep it secure", loops: %i[alerts audit patch_release], intent: :monitor),
      new(key: :improve, title: "Improve its quality", loops: %i[tests simplify speed], intent: :maintain),
      new(key: :compete, title: "Upgrade it based on the competition", loops: %i[compare propose build_accepted], intent: :maintain),
      new(key: :assist, title: "Help me maintain it", loops: %i[triage draft_replies review release_notes], intent: :maintain),
      new(key: :retire, title: "Retire it properly", loops: %i[last_release registry_notice archive], intent: :retire)
    ].freeze

    # Those that can be carried out so far.
    BUILT = %i[revive].freeze

    def built? = BUILT.include?(key)

    def self.fetch(key) = ALL.find { |path| path.key == key } || raise(KeyError, "no path #{key}")
  end
end
