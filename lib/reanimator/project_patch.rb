# frozen_string_literal: true

require "open3"

module Reanimator
  # The difference between a project as it was fetched and as it would be
  # proposed, as git writes it.
  class ProjectPatch
    attr_reader :text

    def initialize(before, after)
      git = Git.executable(Dir.pwd) or raise RepositoryError, "git was not found."
      parent = File.dirname(before)
      names = [before, after].map { |path| File.basename(path) }
      @text, err, status = Open3.capture3(git, "-c", "core.hooksPath=/dev/null", "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color",
        "--src-prefix=a/", "--dst-prefix=b/", *names, chdir: parent)
      raise RepositoryError, "the change could not be written down: #{err.lines.first.to_s.strip}" if status.exitstatus.to_i > 1

      # a/source/x and b/draft/x name the project's x.
      @text = @text.gsub(%r{^(diff --git |--- |\+\+\+ ).*$}) { |line| line.gsub(%r{(?<= )a/#{names[0]}/}, "a/").gsub(%r{(?<= )a/#{names[1]}/}, "a/").gsub(%r{(?<= )b/(?:#{names[0]}|#{names[1]})/}, "b/") }
    end

    def empty? = text.empty?

    # @return [Array<Array(String, Integer, Integer)>] path, lines added, lines removed
    def files
      text.split(/^(?=diff --git )/).reject(&:empty?).map do |part|
        lines = part.lines.drop_while { |line| !line.start_with?("@@") }
        [part[%r{\Adiff --git a/(.+?) b/}, 1], lines.count { |line| line.start_with?("+") }, lines.count { |line| line.start_with?("-") }]
      end
    end
  end
end
