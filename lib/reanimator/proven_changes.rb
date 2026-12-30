# frozen_string_literal: true

require "fileutils"

module Reanimator
  # Changes that were proven and not proposed yet, kept for the next time, so
  # that no one has to carry a file from one run to another.
  class ProvenChanges
    def self.directory
      state = ENV["XDG_STATE_HOME"].to_s
      File.join(state.start_with?("/") ? state : File.join(Dir.home, ".local/state"), "reanimate")
    end

    def initialize(repository, directory: self.class.directory)
      @directory = directory
      @file = File.join(directory, "#{repository.full_name.tr("/", "@")}.patch")
    end

    attr_reader :file

    def any? = File.file?(@file)

    def keep(patch, notes)
      FileUtils.mkdir_p(@directory, mode: 0o700)
      File.write(@file, "#{notes.map { |note| "- #{note}\n" }.join}\n#{patch.text}", perm: 0o600)
    end

    def forget = FileUtils.rm_f(@file)

    def kept_at = File.mtime(@file)

    # What was said of it, above the change itself.
    def notes = File.read(@file, encoding: "UTF-8").scrub[/\A.*?(?=^diff --git )/m].to_s.lines.grep(/\A- /).map { |line| Printable.line(line.delete_prefix("- ").strip) }
  end
end
