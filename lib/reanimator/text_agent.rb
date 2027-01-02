# frozen_string_literal: true

require "tmpdir"

module Reanimator
  # A coding agent used for its judgement alone: text goes in, text comes out
  # (ADR-015). It is started in an empty directory with every tool of its own
  # switched off, because what it reads comes from a stranger's project. An
  # agent with the user's connected apps can reach their mail and their cards,
  # and a sentence in a README could ask it to.
  #
  # It runs with the login the user gave it. Reanimator neither reads nor
  # keeps that.
  class TextAgent
    class Unusable < Error; end

    SECONDS = 600
    # What would tell an agent started from within another that it is one.
    OWN_SESSION = /\A(?:CLAUDECODE|CLAUDE_CODE_|CLAUDE_PID|CLAUDE_EFFORT)/

    def self.named(name)
      {"claude" => Claude, "codex" => Codex}.fetch(name.to_s) { raise Unusable, "#{name.inspect} is not an agent Reanimator knows; it knows claude and codex." }.new
        .tap { |agent| raise Unusable, "#{agent.name} was not found on this machine." unless agent.program }
    end

    # @return [TextAgent] the first one this machine has
    def self.any = [Claude, Codex].map(&:new).find(&:program) || raise(Unusable, "No agent was found on this machine; Reanimator knows claude and codex.")

    def program = @program ||= Git.trusted_path(Dir.pwd).map { |dir| File.join(dir, name) }.find { |path| File.file?(path) && File.executable?(path) }

    # @return [String] what it answered
    # @raise [Unusable] when it did not
    def ask(prompt)
      raise Unusable, "#{name} was not found on this machine." unless program

      Dir.mktmpdir("reanimate-agent-") do |empty|
        answer = File.join(empty, "answer")
        room = File.join(empty, "room").tap { |path| Dir.mkdir(path) }
        environment = ENV.keys.grep(OWN_SESSION).to_h { |key| [key, nil] }
        result = Tool.run(program, *arguments(room, answer), input: prompt, env: environment, chdir: room, seconds: SECONDS)
        raise Unusable, "#{name} did not answer within #{SECONDS / 60} minutes." if result.timed_out
        raise Unusable, "#{name} gave no answer: #{(result.err + result.out).strip.lines.last.to_s.strip[0, 300]}" unless result.success?

        read(result.out, answer)
      end
    end

    private

    # Claude Code, printing one answer. --restricted drops the user's and the
    # project's settings, and --tools "" leaves it none.
    class Claude < TextAgent
      def name = "claude"

      private

      def arguments(_room, _answer)
        ["-p", "--restricted", "--strict-mcp-config", "--tools", "", "--disable-slash-commands", "--no-session-persistence", "--output-format", "text"]
      end

      def read(out, _answer) = out
    end

    # Codex, which has no switch for "no tools". Every feature it says it has
    # is turned off by name. Those that reach the user's accounts, files or the
    # web must be among them, or it is not used: a version that renamed one
    # would otherwise keep it.
    class Codex < TextAgent
      MUST_BE_OFF = %w[apps plugins shell_tool unified_exec browser_use computer_use].freeze

      def name = "codex"

      private

      def arguments(room, answer)
        ["exec", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral", "--ignore-user-config", "--ignore-rules",
          *features.flat_map { |feature| ["--disable", feature] }, "-c", 'web_search="disabled"', "-C", room, "-o", answer, "-"]
      end

      def features
        result = Tool.run(program, "features", "list", seconds: 30)
        listed = result.out.lines.map(&:split)
        missing = MUST_BE_OFF - listed.map(&:first)
        raise Unusable, "This version of codex cannot be shown to be cut off from your accounts and files (#{missing.join(", ")}), so it is not used." unless result.success? && missing.empty?

        (listed.select { |line| line.last == "true" }.map(&:first) | MUST_BE_OFF)
      end

      def read(_out, answer)
        File.read(answer, Tool::LIMIT, encoding: "UTF-8").to_s.scrub
      rescue SystemCallError
        raise Unusable, "#{name} said that it was done and left no answer."
      end
    end
  end
end
