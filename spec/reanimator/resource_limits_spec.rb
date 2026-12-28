# frozen_string_literal: true

# ADR-010 decision 4: generous per-check limits, configurable in the contract
# and capped by the safety floor; meeting one is "we could not tell", never a
# failure of the code.
RSpec.describe Reanimator::ResourceLimits do
  def outcome(output: "", exit_code: 1, signal: nil, success: false, timed_out: false)
    Reanimator::BoundedCommand::Result.new(success: success, output: output, duration: 1.0, timed_out: timed_out,
      exit_code: exit_code, signal: signal)
  end

  it "defaults to 30 minutes of CPU, 4 GiB, 512 processes and 1024 open files" do
    expect(described_class.default.values).to eq(cpu_seconds: 1800, memory_mb: 4096, processes: 512, open_files: 1024)
  end

  describe ".resolve" do
    it "lets a contract lower a limit, or raise one up to the floor's cap" do
      limits, notes = described_class.resolve(memory_mb: 1024, processes: 2048)

      expect(limits[:memory_mb]).to eq(1024)
      expect(limits[:processes]).to eq(2048)
      expect(notes).to be_empty
    end

    it "cuts a limit raised past the safety floor's cap to the cap, and says so" do
      limits, notes = described_class.resolve(memory_mb: 1_000_000)

      expect(limits[:memory_mb]).to eq(Reanimator::SafetyFloor::RESOURCE_CAPS[:memory_mb])
      expect(notes).to eq(["security.limits.memory_mb asked for 1000000, above the safety floor's cap of 16384; 16384 applies."])
    end
  end

  describe "#spawn_options" do
    it "sets CPU time with a grace before SIGKILL, open files, and address space on Linux" do
      options = described_class.default.spawn_options(platform: "x86_64-linux")

      expect(options).to eq(rlimit_cpu: [1800, 1805], rlimit_nofile: [1024, 1024], rlimit_as: [4 << 30, 4 << 30])
    end

    it "leaves out address space where the kernel refuses it, as macOS does" do
      expect(described_class.default.spawn_options(platform: "arm64-darwin25")).not_to have_key(:rlimit_as)
    end
  end

  # Review of #33: "512 MiB" read as a per-check budget while each of 512
  # processes could take that much, and disk was unbounded.
  it "states which limits hold and per what, and what no limit covers" do
    expect(described_class.default.describe(confined: true, platform: "x86_64-linux"))
      .to eq("limits per process 1800s CPU, 4096 MiB address space, 1024 open files; per check 512 processes, " \
        "4096 MiB of scratch space; not limited: memory across processes, a tmpfs a check mounts in a user namespace of " \
        "its own, disk in the workspace")
    expect(described_class.default.describe(confined: false, platform: "arm64-darwin25"))
      .to eq("limits per process 1800s CPU, 1024 open files; no memory (address space) or process count limit here; " \
        "not limited: memory across processes, disk in the workspace")
  end

  describe "#met_by" do
    let(:limits) { described_class.default }

    it "reads the limit a failed check met from how it ended" do
      expect(limits.met_by(outcome(signal: "XCPU", exit_code: nil))).to eq(:cpu_seconds)
      expect(limits.met_by(outcome(exit_code: 152))).to eq(:cpu_seconds)
      expect(limits.met_by(outcome(output: "-e:1:in 'String#*': failed to allocate memory (NoMemoryError)"))).to eq(:memory_mb)
      expect(limits.met_by(outcome(output: "Error: Could not reserve enough space for 4194304KB object heap"))).to eq(:memory_mb) # Java
      expect(limits.met_by(outcome(output: "sh: 1: Cannot fork"))).to eq(:processes)
      expect(limits.met_by(outcome(output: "bash: fork: retry: Resource temporarily unavailable"))).to eq(:processes)
      expect(limits.met_by(outcome(output: "Errno::EMFILE: Too many open files"))).to eq(:open_files)
    end

    it "never reads a pass, a timeout or an ordinary failure as a limit" do
      expect(limits.met_by(outcome(success: true, exit_code: 0, output: "Too many open files"))).to be_nil
      expect(limits.met_by(outcome(timed_out: true, output: "Cannot fork"))).to be_nil
      expect(limits.met_by(outcome(output: "1 example, 1 failure"))).to be_nil
    end
  end

  it "explains a limit by naming it, its value and the key that raises it" do
    expect(described_class.default.explain(:memory_mb)).to eq(
      "The check ran into the memory (address space) limit (4096 MiB per process), so whether the code works is " \
      "unknown. Raise security.limits.memory_mb in .reanimator.yml if the check needs more (the safety floor allows up to 16384)."
    )
  end
end
