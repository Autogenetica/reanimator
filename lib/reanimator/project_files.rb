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

    def initialize(root) = @root = File.realpath(root).dup.force_encoding(Encoding::UTF_8)

    # @return [Boolean] whether this is how a file of the project is spelled
    def self.name?(path)
      path.is_a?(String) && path.valid_encoding? && !path.match?(/[\0\r\n\\]/) && path.split("/", -1).none? { |part| NOT_A_NAME.include?(part.downcase) }
    end

    # A name as a disk that tells neither case nor accents apart has it.
    def self.folded(name) = name.dup.force_encoding(Encoding::UTF_8).scrub.unicode_normalize(:nfd).downcase(:fold)

    # Whether two paths cannot both be made, wherever the disk: they are one
    # name to some, or one is a directory of the other.
    def self.clash?(one, other)
      pairs = one.split("/").zip(other.split("/"))
      shared = pairs.take_while { |mine, theirs| mine && theirs && folded(mine) == folded(theirs) }
      return true if shared.any? { |mine, theirs| mine != theirs }

      [one.count("/"), other.count("/")].min + 1 == shared.size
    end

    # @return [File::Stat, nil] of a plain file, reached without a link
    def stat(path)
      return unless self.class.name?(path)

      return unless exact?(path)

      *directories, _ = path.split("/").each_with_index.map { |_, index| path.split("/")[0..index].join("/") }
      return unless directories.all? { |directory| File.lstat(File.join(root, directory)).directory? }

      File.lstat(File.join(root, path)).then { |found| found if found.file? }
    rescue SystemCallError
      nil
    end

    def file?(path) = !stat(path).nil?

    # Whether anything is there, a link included, or anything whose name this
    # machine's disk would take for the same.
    def taken?(path) = File.symlink?(File.join(root, path)) || File.exist?(File.join(root, path)) || !spelled(path).nil?

    # Whether each part that exists is spelled as the disk has it. On a Mac
    # `.GitHub` opens `.github`, and a rule about one must not miss the other.
    def exact?(path) = spelled(path) == path

    # @return [String, nil] the path as the disk has it, nil where it is not
    def spelled(path)
      found = path.split("/").inject([]) do |place, part|
        names = names_in(File.join(root, *place))
        name = names.include?(part) ? part : names.find { |other| self.class.folded(other) == self.class.folded(part) }
        break unless name

        [*place, name]
      end
      found&.join("/")
    rescue SystemCallError
      nil
    end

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

      directory = path.split("/")[0..-2].inject("") do |place, part|
        (place.empty? ? part : "#{place}/#{part}").tap do |here|
          Dir.mkdir(File.join(root, here)) unless taken?(here)
          raise PolicyViolation, "#{path.inspect} leads out of the project." unless exact?(here) && File.lstat(File.join(root, here)).directory?
        end
      end
      raise PolicyViolation, "#{path.inspect} is there already, and is no plain file of that name." if taken?(path) && !file?(path)

      # Made anew, so that nothing that shared the old one changes with it.
      place = File.join(root, directory, File.basename(path))
      mode = File.lstat(place).mode & 0o777 if file?(path)
      File.unlink(place) if mode
      File.open(place, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW | File::BINARY, mode || 0o644) { |file| file.write(content) }
    rescue SystemCallError => e
      raise PolicyViolation, "#{path.inspect} could not be written: #{e.class.name.split("::").last}."
    end

    def delete(path) = (File.unlink(File.join(root, path)) if file?(path))

    def program?(path) = stat(path)&.then { |found| !(found.mode & 0o111).zero? }

    # Whether a new file can be made there: what there is of its directories
    # are directories, spelled as on the disk, and no part is too long.
    def room_for?(path)
      parts = path.split("/")
      return false if path.bytesize > 1_000 || parts.any? { |part| part.bytesize > 200 }

      (1...parts.size).map { |size| parts.first(size).join("/") }.select { |place| taken?(place) }
        .all? { |place| exact?(place) && File.lstat(File.join(root, place)).directory? }
    end

    # Every entry that is no directory, links among them, without following any.
    # @return [Array<String>]
    def all = entries.map(&:first)

    # The plain files among them, under names that can be written down.
    # @return [Array<String>]
    def files = entries.select { |path, found| found.file? && self.class.name?(path) }.map(&:first)

    private

    # Read as UTF-8 whatever the locale says, as everything beside them is.
    def names_in(directory) = Dir.children(directory, encoding: Encoding::UTF_8)

    def entries(place = "")
      names_in(File.join(root, place)).sort.flat_map do |name|
        next [] if name == ".git"

        path = place.empty? ? name : "#{place}/#{name}"
        found = File.lstat(File.join(root, path))
        found.directory? ? entries(path) : [[path, found]]
      end
    end
  end
end
