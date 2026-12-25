# frozen_string_literal: true

module Reanimator
  # Text a check printed, or a contract wrote, reaches a terminal when the
  # report is shown. Control characters in it - an escape sequence that sets
  # the window title, clears the screen, or worse - would act on that
  # terminal, so they are removed wherever such text is recorded. Newlines
  # and tabs stay.
  module Printable
    CONTROL = /[\x00-\x08\x0B-\x1F\x7F\u0080-\u009F]/

    module_function

    # @param text [String, nil]
    # @return [String, nil]
    def text(text)
      return if text.nil?

      # Read as UTF-8 whatever the locale says: under LANG=C a name's bytes
      # carry another encoding, and could not join the rest of a report.
      utf8 = text.to_s
      utf8 = utf8.dup.force_encoding(Encoding::UTF_8) unless utf8.encoding == Encoding::UTF_8
      utf8.scrub.gsub(CONTROL, "")
    end

    # The same on one line, for a name or a statement a report puts in a line
    # of its own: a line break in one could forge the next line.
    # @return [String, nil]
    def line(text) = text(text)&.gsub(/\s*[\n\t\u2028\u2029]\s*/, " ")
  end
end
