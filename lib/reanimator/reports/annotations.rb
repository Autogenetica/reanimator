# frozen_string_literal: true

module Reanimator
  module Reports
    # Renders findings as GitHub Actions workflow commands (section 16), so a
    # repository that needs a human surfaces on the run page and the pull
    # request without anyone reading a log. One annotation per finding:
    # blocking findings are errors, matching the exit status; advisory ones are
    # notices, which GitHub caps separately and shows with less weight.
    class Annotations
      # @param findings [Array<Finding>]
      def initialize(findings)
        @findings = findings
      end

      # @return [Array<String>]
      def render
        @findings.map do |finding|
          "::#{finding.level} title=#{escape_property("Reanimator: #{finding.title}")}::" \
            "#{escape_data(finding.message)}"
        end
      end

      private

      # Workflow-command escaping: data loses %; properties also lose the
      # separators : and ,. A line break has an escape too, but the runner
      # turns it back into one, and it is the repository's: it goes first,
      # with the control characters.
      def escape_data(text) = Printable.line(text).to_s.gsub("%", "%25")

      def escape_property(text) = escape_data(text).gsub(":", "%3A").gsub(",", "%2C")
    end
  end
end
