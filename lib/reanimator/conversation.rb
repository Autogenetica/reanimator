# frozen_string_literal: true

require "io/console"

module Reanimator
  # Asks the person at the terminal, and takes no silence for a yes: without
  # one there, every answer is the one that changes nothing.
  class Conversation
    # @param yes [Boolean] take the suggested answer to every question
    def initialize(input: $stdin, output: $stdout, yes: false)
      @input = input
      @output = output
      @yes = yes
    end

    def anyone? = @yes || @input.tty?

    # @param choices [Array<String>]
    # @param suggested [Integer] the index that Enter takes
    # @return [Integer, nil] an index, or nil to stop
    def choose(choices, suggested:)
      return suggested if @yes
      return unless anyone?

      loop do
        @output.print("Choose 1 to #{choices.size}, or q to stop [#{suggested + 1}]: ")
        answer = heard
        return if answer.nil? || answer.match?(/\Aq/i)
        return suggested if answer.empty?
        return answer.to_i - 1 if answer.match?(/\A\d+\z/) && answer.to_i.between?(1, choices.size)
      end
    end

    # @param more [Hash{Array(String, String)=>#call}] other answers, by what
    #   is typed and what it does; the question is asked again after
    # @param in_person [Boolean] whether only an answer given here counts
    # @return [Boolean]
    def agree?(question, more: {}, in_person: false)
      return true if @yes && !in_person
      return false unless @input.tty?

      loop do
        forget_what_was_typed
        @output.print("#{question} [y/n#{more.keys.map { |key, meaning| "/#{key} to #{meaning}" }.join}]: ")
        answer = heard&.downcase
        return false if answer.nil? || answer.start_with?("n")
        return true if answer.start_with?("y")

        more.find { |(key, _), _| key == answer }&.last&.call
      end
    end

    private

    # A key pressed during the work is no answer to what was not asked yet.
    def forget_what_was_typed
      @input.iflush if @input.respond_to?(:iflush)
    rescue SystemCallError
      nil
    end

    def heard = @input.gets&.scrub&.strip
  end
end
