# frozen_string_literal: true

require "digest"
require "etc"
require "fileutils"
require "json"

module Reanimator
  # Changes that were proven and not proposed yet, kept for the next time, so
  # that no one has to carry a file from one run to another. Whole files, and
  # what each was before: a change fits only where nothing moved under it.
  class ProvenChanges
    def self.directory
      state = ENV["XDG_STATE_HOME"].to_s
      File.join(state.start_with?("/") ? state : File.join(home, ".local/state"), "reanimate")
    end

    # HOME can be empty or lead nowhere certain; the account's own does not.
    def self.home = ENV["HOME"].to_s.start_with?("/") ? ENV["HOME"] : account_home

    # An account can be missing from the system's list, as in a container.
    def self.account_home = Etc.getpwuid&.dir || raise(RepositoryError, "HOME does not say where your files are. Set it, or XDG_STATE_HOME, where a proven change is kept.")
    private_class_method :home, :account_home

    def initialize(repository, directory: self.class.directory)
      @directory = directory
      @file = File.join(directory, "#{repository.full_name.tr("/", "@")}.json")
    end

    attr_reader :file

    def any? = File.file?(@file)

    # Before the work, since a change that cannot be kept could be lost.
    # @raise [RepositoryError]
    def ready!
      FileUtils.mkdir_p(@directory, mode: 0o700)
      raise RepositoryError, "#{@directory} cannot be written, and a proven change is kept there. Set XDG_STATE_HOME to a place that can." unless File.writable?(@directory)
    rescue SystemCallError => e
      raise RepositoryError, "#{@directory} cannot be made, and a proven change is kept there: #{e.message}"
    end

    # For someone who cannot propose it, to apply with git.
    # @return [String]
    def as_patch(patch) = @file.sub(/json\z/, "patch").tap { |path| File.binwrite(path, patch.for_git, perm: 0o600) }

    def keep(patch, notes)
      ready!
      files = patch.changes.map { |change| {path: change.path, was: change.was && digest(change.was), now: change.now && [change.now].pack("m0")} }
      File.write(@file, JSON.pretty_generate(notes: notes, files: files), perm: 0o600)
    end

    def forget = FileUtils.rm_f([@file, @file.sub(/json\z/, "patch")])

    def kept_at = File.mtime(@file)

    def notes = Array(data["notes"]).map { |note| Printable.line(note.to_s) }

    # @raise [RepositoryError] when it does not fit the project as it is now
    def apply(draft)
      tree = ProjectFiles.new(draft)
      files = data.fetch("files")
      files.each do |file|
        path = file["path"]
        raise RepositoryError, "it changes #{path.inspect}, which Reanimator does not propose." if !ProjectFiles.name?(path) || path.match?(ChangeRules::OFF_LIMITS)
        raise RepositoryError, "#{path} is not what it was." unless file["was"] ? tree.read(path)&.then { |now| digest(now) } == file["was"] : !tree.taken?(path)
      end
      files.each { |file| file["now"] ? tree.write(file["path"], file["now"].unpack1("m0")) : tree.delete(file["path"]) }
    rescue KeyError, TypeError, ArgumentError, NoMethodError
      raise RepositoryError, "what was kept of it cannot be read."
    end

    private

    def digest(bytes) = Digest::SHA256.hexdigest(bytes)

    def data
      JSON.parse(File.read(@file, encoding: "UTF-8")).then { |read| read.is_a?(Hash) ? read : {} }
    rescue JSON::ParserError, SystemCallError
      {}
    end
  end
end
