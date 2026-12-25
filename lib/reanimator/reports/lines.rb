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
    # Every report that quotes a repository prepends this, and writes no
    # line break of its own but BREAK.
    module Lines
      BREAK = "<#{SecureRandom.hex(16)}>"

      # Wide enough to push a line off the screen, or to the start of the next
      # one; no report aligns anything so far.
      GAP = /(?<=\S)[^\S\n]{9,}/

      def render = Lines.settle(super)

      def self.settle(text) = Printable.text(text).gsub(/\s*[\n\u2028\u2029]\s*/, " ").gsub(GAP, " ").gsub(BREAK, "\n")
    end
  end
end
