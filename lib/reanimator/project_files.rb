# frozen_string_literal: true

module Reanimator
  # Reads and writes files of a copy whose content is a stranger's, and which
  # its own code may have changed since. A name counts only as a plain path of
  # the copy, in the one spelling it has, and no link is followed anywhere on
  # the way, so that what was checked is what is touched.
  class ProjectFiles
    # More than any source file, and little enough to hold.
    LIMIT = 5_000_000
    NOT_A_NAME = ["", ".", "..", ".git"].freeze

    attr_reader :root

    def initialize(root) = @root = File.realpath(root)

    # @return [Boolean] whether this is how a file of the project is spelled
    def self.name?(path)
      path.is_a?(String) && path.valid_encoding? && !path.match?(/[\0\r\n\\]/) && path.split("/", -1).none? { |part| NOT_A_NAME.include?(part.downcase) }
    end

    # @return [File::Stat, nil] of a plain file, reached without a link
    def stat(path)
      return unless self.class.name?(path)

      *directories, _ = path.split("/").each_with_index.map { |_, index| path.split("/")[0..index].join("/") }
      return unless directories.all? { |directory| File.lstat(File.join(root, directory)).directory? }

      File.lstat(File.join(root, path)).then { |found| found if found.file? }
    rescue SystemCallError
      nil
    end

    def file?(path) = !stat(path).nil?

    # Whether anything is there, a link included.
    def taken?(path) = File.symlink?(File.join(root, path)) || File.exist?(File.join(root, path))

    # @return [String, nil] its bytes, or nil for what is no plain file of the
    #   project, or larger than the limit
    def read(path, limit: LIMIT)
      return unless file?(path)

      File.open(File.join(root, path), File::RDONLY | File::NOFOLLOW | File::NONBLOCK | File::BINARY) do |file|
        next unless file.stat.file? && file.stat.size <= limit

        text = file.read(limit + 1).to_s
        text if text.bytesize <= limit
      end
    rescue SystemCallError
      nil
    end

    # @return [String, nil] the same, as text
    def text(path, limit: LIMIT) = read(path, limit: limit)&.force_encoding(Encoding::UTF_8)&.then { |text| text if text.valid_encoding? }

    # @raise [PolicyViolation] when the path is none of the project's
    def write(path, content)
      raise PolicyViolation, "#{path.inspect} is not a path inside the project." unless self.class.name?(path)

      directory = path.split("/")[0..-2].inject(root) do |place, part|
        File.join(place, part).tap do |full|
          Dir.mkdir(full) unless File.symlink?(full) || File.exist?(full)
          raise PolicyViolation, "#{path.inspect} leads out of the project." unless File.lstat(full).directory?
        end
      end
      File.open(File.join(directory, File.basename(path)), File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW | File::BINARY, 0o644) { |file| file.write(content) }
    rescue SystemCallError => e
      raise PolicyViolation, "#{path.inspect} could not be written: #{e.class.name.split("::").last}."
    end

    def delete(path) = (File.unlink(File.join(root, path)) if file?(path))

    # Every entry that is no directory, links among them, without following any.
    # @return [Array<String>]
    def all(place = "")
      Dir.children(File.join(root, place)).sort.flat_map do |name|
        next [] if name == ".git"

        path = place.empty? ? name : "#{place}/#{name}"
        found = File.lstat(File.join(root, path))
        found.directory? ? all(path) : [path]
      end
    end
  end
end
