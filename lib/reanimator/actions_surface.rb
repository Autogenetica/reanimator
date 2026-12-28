# frozen_string_literal: true

require "json"
require "psych"
require "securerandom"

module Reanimator
  # Delivers findings to the place a human will see them in CI (section 16)
  # without platform work: inside GitHub Actions, annotations go to standard
  # output and a summary is appended to the job summary. Outside Actions it
  # prints reports plainly and publishes nothing - the exit status still
  # carries the signal.
  #
  # Reports quote repository-controlled text (criterion claims, details, run
  # reasons), and inside Actions any line starting with "::" is a workflow
  # command, and so is "##[" anywhere in one, an older form that the runner
  # still reads. So reports are printed between ::stop-commands:: markers with a
  # fresh token, and the summary's code fence is longer than any run of
  # backticks in it, so repository text can neither forge an annotation nor
  # switch the real ones off. What cannot stand between markers, a warning
  # and machine output, is written so that it holds neither form
  # ({warning}, {json}, {yaml}).
  module ActionsSurface
    module_function

    def active?(env = ENV) = env["GITHUB_ACTIONS"] == "true"

    # Prints a report whose text the repository partly controls. An escape
    # sequence in it could rewrite what the terminal already shows, the line
    # that says how checks were held included.
    def print_report(text, env: ENV, out: $stdout)
      text = Printable.text(text)
      return out.puts(text) unless active?(env)

      token = SecureRandom.hex(16)
      out.puts("::stop-commands::#{token}", text, "::#{token}::")
    end

    # A warning, which any library user's process may print at any time, so
    # that no marker can go around it.
    def warning(severity, message) = "reanimator #{severity}: #{Printable.line(message).to_s.gsub("##[", "# #[")}\n"

    # JSON escapes line breaks, so only the older form is left. "##[" can
    # stand only in a string, where the escape reads back as the same text.
    # So can the control characters above ASCII, which JSON leaves as they
    # are and some terminals act on.
    def json(data)
      JSON.pretty_generate(data).gsub("##[", "#\\u0023[").gsub(/[\u007F-\u009F]/) { |char| format("\\u%04x", char.ord) }
    end

    # The same for YAML, where text of several lines would be written as such:
    # any that holds a break or the older form is quoted, on one line. Only
    # inside Actions, since it reads worse and means the same.
    # @param text [String] a YAML document
    def yaml(text, env: ENV)
      return text unless active?(env)

      document = Psych.parse_stream(text)
      document.each do |node|
        next unless node.is_a?(Psych::Nodes::Scalar) && node.value.match?(/[\r\n]|##\[/)

        node.plain = false
        node.quoted = true
        node.style = Psych::Nodes::Scalar::DOUBLE_QUOTED
      end
      document.to_yaml(nil, line_width: -1).gsub("##[", "#\\x23[")
    end

    # @param annotations [Array<String>] workflow-command lines
    # @param summaries [Array<Array(String, String)>] [heading, body] pairs
    def publish(annotations:, summaries:, env: ENV, out: $stdout, err: $stderr)
      return unless active?(env)

      annotations.each { |line| out.puts(line) }
      write_summary(summaries.map { |heading, body| section(heading, body) }.join("\n\n"), env, err)
    end

    # The heading quotes the repository too, by name or family id, and outside
    # the fence its Markdown and HTML would be live: a `<br>` there began a
    # line of its own. So it is the first line inside.
    def section(heading, body)
      text = "#{Printable.line(heading)}\n\n#{body}"
      fence = "`" * [3, text.scan(/`+/).map(&:size).max.to_i + 1].max
      "### Reanimator\n\n#{fence}\n#{text}\n#{fence}"
    end

    # A summary that cannot be written is reported, not raised: the findings
    # and exit status already carry the signal.
    def write_summary(text, env, err)
      path = env["GITHUB_STEP_SUMMARY"].to_s
      File.write(path, "#{text}\n", mode: "a") unless path.empty?
    rescue SystemCallError => e
      err.puts("reanimator: could not write the job summary (#{e.message})")
    end
  end
end
