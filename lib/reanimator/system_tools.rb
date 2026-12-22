# frozen_string_literal: true

module Reanimator
  # Where the programs that hold a check in are found: only in fixed system
  # directories that the invoking user cannot write to (ADR-010).
  #
  # PATH cannot be trusted for them. A relative entry - `bin`, `.`, Rails'
  # `.git/safe/../../bin` - resolves against Reanimator's working directory,
  # usually the repository under review, so a committed `bin/unshare` would
  # run on the host before anything was proven, and could fake the probe.
  # An absolute entry under the user's home is no better: the repository's
  # own code, run earlier by an unconfined step, could have written it.
  module SystemTools
    DIRS = %w[/usr/bin /bin /usr/sbin /sbin /usr/local/bin].freeze

    module_function

    # @return [String, nil] the tool's absolute path, or nil when no trusted
    #   system directory holds it
    def path(name)
      trusted_dirs.each do |dir|
        candidate = File.join(dir, name)
        return candidate if File.file?(candidate) && File.executable?(candidate) && trusted?(candidate)
      end
      nil
    end

    # The system directories that may be searched, in order, as a PATH.
    def search_path = trusted_dirs.join(File::PATH_SEPARATOR)

    def trusted_dirs = DIRS.select { |dir| File.directory?(dir) && trusted?(dir) }

    # Whether a path, through every link and every directory above it, is
    # owned by the system and writable by no one else.
    def trusted?(path)
      real = File.realpath(path)
      chain = real.split("/").reject(&:empty?).inject(["/"]) { |dirs, part| dirs << File.join(dirs.last, part) }
      chain.all? { |entry| File.stat(entry).then { |stat| system_owner?(stat.uid) && (stat.mode & 0o022).zero? } }
    rescue SystemCallError
      false
    end

    # Root, or, inside a user namespace with no root of its own, the number
    # the kernel shows for every user it does not map. A confined check is in
    # one, and a suite that confines checks itself (this one) runs there: the
    # host's root is shown as that number. So is any other user of the host,
    # but never the invoking user, who is mapped, and whose files are what
    # must not be trusted.
    def system_owner?(uid)
      uid.zero? || (uid == unmapped_uid)
    end

    # The number unmapped users are shown as, or nil where root is mapped.
    def unmapped_uid(map: "/proc/self/uid_map", overflow: "/proc/sys/kernel/overflowuid")
      ranges = File.readlines(map).map { |line| line.split.map(&:to_i) }
      return if ranges.empty? || ranges.any? { |inside, _, count| inside.zero? && count.positive? }
      number = Integer(File.read(overflow).strip)
      number unless ranges.any? { |inside, _, count| (inside...(inside + count)).cover?(number) }
    rescue SystemCallError, ArgumentError
      nil
    end
  end
end
