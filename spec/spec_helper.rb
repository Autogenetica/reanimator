# frozen_string_literal: true

require "reanimator"
require "timecop"
require "tmpdir"
require "fileutils"

# Git exports GIT_DIR and the like to hooks, and they override `git -C`: run
# from a hook, the fixtures' commits would land in this repository.
IO.popen(%w[git rev-parse --local-env-vars], &:readlines).each { |name| ENV.delete(name.chomp) }

Dir[File.join(__dir__, "support", "**", "*.rb")].sort.each { |file| require file }

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed

  config.include RepositoryFixture
  config.include CrashingDetector

  # Every fixture repository is created under a temp dir tracked per-example
  # and removed afterward, so specs never leak working trees.
  config.after do
    Array(@fixture_dirs).each { |dir| FileUtils.remove_entry(dir, true) }
  end

  # Fixtures are this suite's own code, and most examples that run a check are
  # about something else than how it is held, so they run where a host cannot
  # confine too. The default, which refuses, has examples of its own
  # (allow_unconfined_spec.rb).
  config.before do
    Reanimator.configuration.allow_unconfined = true
  end

  # Keep configuration hermetic: reset any per-test overrides.
  config.after do
    Reanimator.configuration = nil
  end
end
