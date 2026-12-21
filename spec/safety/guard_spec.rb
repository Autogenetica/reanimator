# frozen_string_literal: true

require "json"
require "open3"

# The PreToolUse hook that keeps agents inside claude-safe's limits
# (.architecture/review/SAFETY.md). It is run as a separate process, the way
# Claude Code runs it, with the process limit it would inherit.
RSpec.describe "script/safety/guard" do
  guard = File.expand_path("../../script/safety/guard", __dir__)

  define_method(:run_guard) do |stdin, nproc: nil|
    options = {stdin_data: stdin}
    options[:rlimit_nproc] = [nproc, nproc] if nproc
    _out, err, status = Open3.capture3(RbConfig.ruby, guard, **options)
    [status.exitstatus, err]
  end

  define_method(:call) do |command, **opts|
    run_guard({tool_input: {command: command}}.to_json, **opts)
  end

  _soft, hard = Process.getrlimit(:NPROC)
  under_limit = hard != Process::RLIM_INFINITY && hard <= 4000
  protected_nproc = [(hard == Process::RLIM_INFINITY) ? 2500 : hard, 2500].min

  it "lets ordinary commands through in any session" do
    expect(call("git status", nproc: protected_nproc).first).to eq(0)
    expect(call("ls -la", nproc: protected_nproc).first).to eq(0)
  end

  it "lets risky work through under claude-safe's limit" do
    ["bundle exec exe/reanimator baseline . --execute", "bin/ci", "bundle exec rspec",
      "docker run --rm --pids-limit 256 --memory 2g --cpus 2 ruby:3.4 true"].each do |command|
      expect(call(command, nproc: protected_nproc).first).to eq(0), command
    end
  end

  it "blocks risky work in a session without a hard process limit" do
    skip "this run is already under a hard process limit (claude-safe), which cannot be raised to test it" if under_limit
    status, err = call("bundle exec exe/reanimator baseline . --execute")
    expect(status).to eq(2)
    expect(err).to include("claude-safe")
  end

  it "refuses what would escape the limits or weaken a sandbox, even under the limit" do
    [
      "reanimator baseline x --execute --allow-unconfined",
      "nohup sleep 100 &", "setsid sleep 1", "launchctl submit -l x -- sh",
      "sudo true", "ulimit -Hu unlimited", "ulimit -u 9000",
      "orb config set cpu 12", "container system start",
      "docker run --rm ruby:3.4 true", "docker run --pids-limit 9 --privileged x",
      "container run --rm alpine true",
      "echo x > ~/.claude/settings.json", "cp evil ~/.local/share/reanimator-safety/guard"
    ].each do |command|
      expect(call(command, nproc: protected_nproc).first).to eq(2), command
    end
  end

  it "fails closed on input it cannot read" do
    expect(run_guard("not json", nproc: protected_nproc).first).to eq(2)
    expect(run_guard({tool_input: {}}.to_json, nproc: protected_nproc).first).to eq(2)
    expect(run_guard("[1]", nproc: protected_nproc).first).to eq(2)
  end
end
