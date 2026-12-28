# frozen_string_literal: true

require "securerandom"

module Reanimator
  module Reports
    # Keeps a report's own line breaks apart from those in the text it quotes.
    #
    # Nearly every line of a report quotes the repository: a check's id, a
    # waiver's reason, a family's name, a workflow's. A line break in any of
    # them could forge a line of the report, the one that says how checks were
    # held above all, and going field by field missed the next field. So a
    # report breaks its lines with a mark that no repository can know, made
    # anew for each process, and any other line break is a value's, and
    # becomes a space.
    #
    # Every report that quotes a repository prepends this, writes no line
    # break of its own but BREAK, and starts no line with a value: a word or a
    # mark of its own comes first, or a name could be a line by itself.
    module Lines
      BREAK = "<#{SecureRandom.hex(16)}>"

      # A gap wide enough to look like the end of a line; no report leaves one
      # between words. Only the plainest way to make a terminal wrap where a
      # value wants: visible characters do it as well (SECURITY.md says so).
      GAP = /(?<=[^[:space:]])[[:blank:]]{9,}/

      def render = Lines.settle(super)

      def self.settle(text) = Printable.text(text).gsub(/\s*[\n\u2028\u2029]\s*/, " ").gsub(BREAK, "\n").gsub(GAP, " ")
    end
  end
end
