# frozen_string_literal: true

module Reanimator
  # Per-check resource limits (specification section 12, ADR-010 decision 4).
  # The defaults are generous - a real suite should never meet them - so that
  # meeting one means a runaway, not a slow test. A contract may lower any of
  # them under `security: { limits: ... }`, and raise one only as far as the
  # safety floor's cap ({SafetyFloor::RESOURCE_CAPS}).
  #
  # Each limit is a per-process rlimit, applied where the host can honour it:
  #
  # - CPU time and open files everywhere.
  # - Address space on Linux only: macOS refuses RLIMIT_AS (setrlimit answers
  #   EINVAL), so there it is not applied and the report says so.
  # - Process count only inside confinement. RLIMIT_NPROC counts every process
  #   the user owns on the host, so outside a user namespace a limit of 512
  #   would stop a desktop session's checks from forking at all; inside one it
  #   counts the check's own processes.
  #
  # Meeting a limit is an *error* - "we could not tell" - not a failure of the
  # code (ADR-010 decision 4), and the message names the limit and its key.
  class ResourceLimits
    DEFAULTS = {cpu_seconds: 1800, memory_mb: 4096, processes: 512, open_files: 1024}.freeze

    KEYS = DEFAULTS.keys.freeze

    LABELS = {
      cpu_seconds: "CPU time", memory_mb: "memory (address space)",
      processes: "process count", open_files: "open files"
    }.freeze

    UNITS = {cpu_seconds: "s", memory_mb: " MiB", processes: " processes", open_files: " open files"}.freeze

    # A confined check can still make a user namespace of its own and mount
    # a tmpfs there of any size, outside its scratch budget. Closing that
    # (max_user_namespaces) would also end confinement nested inside a check,
    # which the stewardship job runs, so it is named instead (ADR-010).
    NESTED_TMPFS = "a tmpfs a check mounts in a user namespace of its own"

    # Seconds between SIGXCPU and SIGKILL, so a CPU-bound check is stopped by
    # a signal that names the cause rather than an anonymous kill.
    CPU_GRACE = 5

    # What a failed check's own output says when it met each limit. Only a
    # check that already failed is read this way, so a misreading can turn a
    # failure into an error - both block - and never anything into a pass.
    SIGNS = {
      cpu_seconds: /CPU time limit exceeded/i,
      memory_mb: /failed to allocate memory|Cannot allocate memory|NoMemoryError|MemoryError|std::bad_alloc|out of memory|Could not reserve enough space/i,
      processes: /fork: (retry: )?Resource temporarily unavailable|Cannot fork|can't fork|fork failed|Resource temporarily unavailable - fork/i,
      open_files: /Too many open files/i
    }.freeze

    attr_reader :values

    # The defaults, lowered or raised as the contract declares, and clamped to
    # the floor. Returns the limits and a note for each value the floor cut.
    # @param declared [Hash, nil] `security: { limits: }` from the contract
    # @return [Array(ResourceLimits, Array<String>)]
    def self.resolve(declared)
      values = DEFAULTS.merge((declared || {}).transform_keys(&:to_sym).slice(*KEYS))
      notes = []
      values = values.to_h do |key, value|
        cap = SafetyFloor::RESOURCE_CAPS.fetch(key)
        next [key, value] if value <= cap

        notes << "security.limits.#{key} asked for #{value}, above the safety floor's cap of #{cap}; #{cap} applies."
        [key, cap]
      end
      [new(values), notes]
    end

    def self.default = new(DEFAULTS)

    def initialize(values)
      @values = DEFAULTS.merge(values).freeze
      freeze
    end

    def [](key) = values.fetch(key)

    # Only what differs from the defaults, for export and fingerprinting.
    def declared = values.reject { |key, value| DEFAULTS[key] == value }

    # rlimit options for Process.spawn. The process-count limit is left to
    # the confinement backend, which sets it inside the user namespace.
    # @param platform [String]
    def spawn_options(platform: RUBY_PLATFORM)
      options = {
        rlimit_cpu: [self[:cpu_seconds], self[:cpu_seconds] + CPU_GRACE],
        rlimit_nofile: [self[:open_files], self[:open_files]]
      }
      bytes = self[:memory_mb] * 1024 * 1024
      options[:rlimit_as] = [bytes, bytes] if platform.include?("linux")
      options
    end

    # The limits that hold for a check on this host, as the report states
    # them: per process or per check, and what no limit covers. Address space
    # and CPU bound each process, so a check's processes together may use
    # more; nothing bounds what a check writes into its workspace.
    def describe(confined:, platform: RUBY_PLATFORM)
      linux = platform.include?("linux")
      per_process = ["#{self[:cpu_seconds]}s CPU"]
      per_process << "#{self[:memory_mb]} MiB address space" if linux
      per_process << "#{self[:open_files]} open files"
      parts = ["limits per process #{per_process.join(", ")}"]
      parts << "per check #{self[:processes]} processes, #{self[:memory_mb]} MiB of scratch space" if confined
      missing = []
      missing << :memory_mb unless linux
      missing << :processes unless confined
      parts << "no #{missing.map { |key| LABELS[key] }.join(" or ")} limit here" if missing.any?
      parts << "not limited: #{unlimited(confined: confined).join(", ")}"
      parts.join("; ")
    end

    # What no limit here covers. A tmpfs in a namespace of the check's own
    # escapes only the scratch budget, which exists only when confined.
    def unlimited(confined:)
      ["memory across processes", *(confined ? [NESTED_TMPFS] : []), "disk in the workspace"]
    end

    # The limit a failed check met, or nil.
    # @param outcome [BoundedCommand::Result]
    def met_by(outcome)
      return if outcome.success? || outcome.timed_out?
      return :cpu_seconds if outcome.signal == "XCPU" || outcome.exit_code == 128 + Signal.list.fetch("XCPU")

      SIGNS.find { |_, sign| outcome.output.match?(sign) }&.first
    end

    # Why a check that met a limit proves nothing, naming the key to raise.
    # @param scope [Hash{Symbol=>Array(String, String)}] a label and what
    #   the limit bounds ("check" or "process") where a confinement backend
    #   holds a limit differently
    def explain(key, scope: {})
      cap = SafetyFloor::RESOURCE_CAPS.fetch(key)
      label, per = scope.fetch(key) { [LABELS.fetch(key), (key == :processes) ? "check" : "process"] }
      "The check ran into the #{label} limit (#{values[key]}#{UNITS[key]} per #{per}), so whether the code " \
        "works is unknown. Raise security.limits.#{key} in .reanimator.yml if the check needs more (the safety floor " \
        "allows up to #{cap})."
    end
  end
end
