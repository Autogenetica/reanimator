# frozen_string_literal: true

RSpec.describe Reanimator::Discovery do
  def discover(**kwargs)
    Reanimator::Discovery.new(make_repository(**kwargs)).run
  end

  describe "a conventional Ruby gem" do
    subject(:result) do
      root = make_repo(files: {
        "Gemfile" => "source 'https://rubygems.org'\ngemspec\n",
        "Gemfile.lock" => "GEM\n",
        "widget.gemspec" => "Gem::Specification.new do |s|\n  s.required_ruby_version = '>= 3.1.0'\nend\n",
        ".rspec" => "--require spec_helper\n",
        ".standard.yml" => "ruby_version: 3.1\n",
        "exe/widget" => "#!/usr/bin/env ruby\n"
      })
      File.chmod(0o755, File.join(root, "exe/widget"))
      Reanimator::Discovery.new(Reanimator::Repository.at(root)).run
    end

    it "detects the gem, its commands, and its runtime pin with provenance" do
      expect(result.fact?(:ruby_gem)).to be(true)
      expect(result[:ruby_gem].confidence.to_sym).to eq(:high)
      expect(result[:ruby_gem].provenance.source).to eq("widget.gemspec")

      expect(result.discovered_commands).to include(
        tests: "bundle exec rspec",
        lint: "bundle exec standardrb",
        build: "gem build widget.gemspec"
      )
      expect(Array(result.value(:supported_ruby))).to eq([">= 3.1.0"])
    end

    it "suggests the ruby-cli profile because it ships an executable" do
      expect(result.suggested_profile).to eq(:"ruby-cli")
    end

    it "offers the shipped executable as the proof that it boots" do
      expect(result.discovered_commands).to include(executable: "bundle exec exe/widget --help")
      expect(result.command_fact(:executable).provenance.source).to eq("exe/widget")
    end
  end

  # Each case is a layout found in a real gem: bin/ holds test runners,
  # Rails binstubs and placeholders as often as it holds a CLI, and only the
  # gemspec says which.
  describe "what a gem ships from bin/" do
    def shipped(gemspec, files)
      root = make_repo(files: {"widget.gemspec" => gemspec}.merge(files))
      files.each_key { |path| File.chmod(0o755, File.join(root, path)) }
      Reanimator::Discovery.new(Reanimator::Repository.at(root)).run
    end

    it "leaves out a test runner the gemspec never declares (heartcombo/devise)" do
      result = shipped("Gem::Specification.new { |s| s.name = 'widget' }\n", "bin/test" => "#!/bin/sh\n")
      expect(result.fact?(:executables)).to be(false)
      expect(result.suggested_profile).to eq(:"ruby-gem")
      expect(result.discovered_commands).not_to have_key(:executable)
    end

    it "leaves out a Rails binstub and a placeholder (rails/solid_queue, dry-rb/dry-types)" do
      result = shipped("s.bindir = 'exe'\ns.executables = Dir['exe/*'].map { |f| File.basename(f) }\n",
        "bin/rails" => "#!/usr/bin/env ruby\n", "bin/.gitkeep" => "")
      expect(result.fact?(:executables)).to be(false)
    end

    it "takes the executables the gemspec names, and only those (faker, sidekiq)" do
      result = shipped(%(s.executables = ["widget", "widgetmon"]\n),
        "bin/widget" => "x", "bin/widgetmon" => "x", "bin/widgetload" => "x", "bin/lint-herb" => "x", "bin/mon" => "x", "bin/wid" => "x")
      expect(result.value(:executables)).to eq(%w[bin/widget bin/widgetmon])
      expect(result.suggested_profile).to eq(:"ruby-cli")
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib bin/widget --help")
    end

    it "reads a %w list spread over several lines (basecamp/kamal)" do
      result = shipped("s.executables = %w[\n  widget\n  widgetctl\n]\n",
        "bin/widget" => "x", "bin/widgetctl" => "x", "bin/release" => "x")
      expect(result.value(:executables)).to eq(%w[bin/widget bin/widgetctl])
    end

    it "takes all of bin/ but bundler's own scripts when the list is built from it (jnunemaker/httparty)" do
      result = shipped("s.executables = `git ls-files -- bin/*`.split(\"\\n\").map { |f| File.basename(f) }\n",
        "bin/widget" => "x", "bin/setup" => "x", "bin/console" => "x")
      expect(result.value(:executables)).to eq(%w[bin/widget])
    end

    it "offers the executable named after the gem to prove it boots (sidekiq's kiq sorts first)" do
      result = shipped(%(s.executables = ["widget", "aaa"]\n), "bin/widget" => "x", "bin/aaa" => "x")
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib bin/widget --help")
    end

    it "reads every way a gemspec adds to its executables (stackprof, slack-ruby-client)" do
      [
        "s.executables << 'widget'\n",
        "s.executables.push('widget')\n",
        "s.executables += %w[widget]\n",
        "s.executables =\n  ['widget']\n",
        "Gem::Specification.new { |s| s.executables = %w(widget) }\n"
      ].each do |gemspec|
        result = shipped(gemspec, "bin/widget" => "x", "bin/test" => "x")
        expect(result.value(:executables)).to eq(%w[bin/widget]), gemspec
      end
    end

    it "reads only what the code says, not comments or prose that mention it" do
      commented = shipped("# s.executables = ['widget']\n", "bin/widget" => "x")
      expect(commented.fact?(:executables)).to be(false)

      remarked = shipped("s.executables = ['widget'] # dev scripts live in bin/\n",
        "bin/widget" => "x", "bin/rails" => "x")
      expect(remarked.value(:executables)).to eq(%w[bin/widget])

      prose = shipped("s.description = <<~TEXT\n  s.executables = all of bin/\nTEXT\n", "bin/rails" => "x")
      expect(prose.fact?(:executables)).to be(false)

      code_words = shipped("s.executables = s.files.grep(%r{^exe/}) { |f| File.basename(f) }\n",
        "exe/widget" => "x", "bin/exe" => "x", "bin/f" => "x")
      expect(code_words.value(:executables)).to eq(%w[exe/widget])

      pattern = shipped("s.executables = s.files.grep(%r{test}) { |f| File.basename(f) }\n", "bin/test" => "x")
      expect(pattern.fact?(:executables)).to be(false)
    end

    it "runs no bin/ script it only swept up, though the gem ships it (Dir['bin/*'])" do
      result = shipped("s.executables = Dir['bin/*'].map { |f| File.basename(f) }\n",
        "bin/test" => "x", "bin/zzz" => "x")
      expect(result.value(:executables)).to eq(%w[bin/test bin/zzz])
      expect(result.discovered_commands).not_to have_key(:executable)
    end

    it "honours a bindir set elsewhere (gli)" do
      result = shipped("s.bindir = 'exe'\ns.executables = 'widget'\n", "exe/widget" => "x", "bin/widget" => "x")
      expect(result.value(:executables)).to eq(%w[exe/widget])
    end

    it "reads a gemspec it cannot parse, or one far too large, as naming nothing, and quickly" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      unclosed = shipped("s.executables = [\n" + "  'widget',\n" * 20_000, "bin/widget" => "x")
      huge = shipped("s.executables = ['widget']\n" + "#" * (Reanimator::FloorReader::MAX_BYTES + 1), "bin/widget" => "x")

      expect(unclosed.fact?(:executables)).to be(false)
      expect(huge.fact?(:executables)).to be(false)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 10
    end

    # Round 2 of review on #29: the strings a gemspec removes were read as
    # names, so bin/console became the boot check.
    it "takes the scripts a gemspec leaves out as left out" do
      files = {"bin/console" => "x", "bin/setup" => "x", "bin/mytool" => "x"}
      [
        "s.executables = s.files.grep(%r{\\Abin/}).map { |f| File.basename(f) } - %w[console setup]\n",
        "s.executables = Dir['bin/*'].map { |f| File.basename(f) }.reject { |f| %w[console setup].include?(f) }\n"
      ].each do |gemspec|
        result = shipped(gemspec, files)
        expect(result.value(:executables)).to eq(%w[bin/mytool]), gemspec
        expect(result.discovered_commands).not_to have_key(:executable), gemspec
      end

      # The "\n" a list is split on is no executable either.
      split = make_repository(files: {"widget.gemspec" => "s.executables = `git ls-files -- bin/*`.split(\"\\n\")\n"})
      expect(Reanimator::ShippedExecutables.declaration(split)).to include(names: [], from_bin: true)
    end

    # Round 3 of review on #29: `-=` was read like `+=`, so the scripts it
    # removes became named, and bin/console the boot check.
    it "reads only the operators that add, and only on executables" do
      files = {"bin/console" => "x", "bin/setup" => "x", "bin/wdg" => "x"}
      minus = shipped("s.executables = ['wdg']\ns.executables -= %w[console setup]\n", files)
      expect(minus.value(:executables)).to eq(%w[bin/wdg])
      expect(minus.discovered_commands[:executable]).to eq("ruby -Ilib bin/wdg --help")

      [
        "s.executables ||= ['wdg']\n", "s.executables &&= ['wdg']\n", "s.executables |= ['wdg']\n",
        "s.executables.concat(['wdg'])\n", "s.executables.append('wdg')\n", "s.executables.unshift('wdg')\n"
      ].each do |gemspec|
        expect(shipped(gemspec, files).value(:executables)).to eq(%w[bin/wdg]), gemspec
      end

      [
        "s.files += ['console']\n", "s.files ||= ['console']\n", "s.files << 'console'\n",
        "s.require_paths.push('setup')\n",
        "s.executables + ['console']\n",
        "s.executables = %w[wdg console setup] - %w[console setup]\n"
      ].each do |gemspec|
        expect(Array(shipped(gemspec, files).value(:executables))).not_to include("bin/console"), gemspec
      end
    end

    it "boots a bin/ executable the gemspec names though it is not named after the gem" do
      result = shipped("s.executables = ['wdg']\n", "bin/wdg" => "x", "bin/test" => "x")
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib bin/wdg --help")
    end

    it "boots the gem-named script of a list built from bin/, and nothing else in it" do
      result = shipped("s.executables = Dir['bin/*'].map { |f| File.basename(f) }\n", "bin/widget" => "x", "bin/test" => "x")
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib bin/widget --help")
    end

    it "keeps bin/ when the bindir is computed, and not when it is set elsewhere" do
      computed = shipped("s.bindir = File.join('b', 'in')\ns.executables = ['widget']\n", "bin/widget" => "x")
      expect(computed.value(:executables)).to eq(%w[bin/widget])
    end

    it "takes no bin/ name from a gemspec whose bindir is elsewhere, beside one whose is not" do
      root = make_repo(files: {
        "widget.gemspec" => "s.executables = ['widget']\n",
        "widget-tools.gemspec" => "s.bindir = 'exe'\ns.executables = ['console']\n",
        "bin/widget" => "x", "bin/console" => "x"
      })
      expect(Reanimator::ShippedExecutables.call(Reanimator::Repository.at(root))).to eq(%w[bin/widget])
    end

    it "leaves out a dotfile or a directory in exe/" do
      root = make_repo(files: {"widget.gemspec" => "x", "exe/.gitkeep" => "", "exe/tools/run" => "x", "exe/widget" => "x"})
      expect(Reanimator::ShippedExecutables.call(Reanimator::Repository.at(root))).to eq(%w[exe/widget])
    end

    it "reads names written as a sum or a frozen list" do
      result = shipped("s.executables = %w[widget] + ['widgetctl'].freeze\n",
        "bin/widget" => "x", "bin/widgetctl" => "x", "bin/test" => "x")
      expect(result.value(:executables)).to eq(%w[bin/widget bin/widgetctl])
    end

    it "takes ./bin as bin" do
      result = shipped("s.bindir = './bin/'\ns.executables = ['widget']\n", "bin/widget" => "x")
      expect(result.value(:executables)).to eq(%w[bin/widget])
    end

    it "still counts exe/ without asking, and boots it ahead of a bin/ copy" do
      result = shipped(%(s.executables = ["widget"]\n), "exe/widget" => "x", "bin/widget" => "x")
      expect(result.value(:executables)).to eq(%w[exe/widget bin/widget])
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib exe/widget --help")
    end
  end

  describe "a gem's shipped executable" do
    # Checkouts carry the executable bit; fixtures have to set it.
    def discover_gem(files, executable: [])
      root = make_repo(files: {"widget.gemspec" => "x"}.merge(files))
      executable.each { |path| File.chmod(0o755, File.join(root, path)) }
      Reanimator::Discovery.new(Reanimator::Repository.at(root)).run
    end

    it "does not offer bin/ developer scripts" do
      result = discover_gem({"bin/console" => "#!/bin/sh\n", "bin/setup" => "#!/bin/sh\n"},
        executable: %w[bin/console bin/setup])
      expect(result.discovered_commands).not_to have_key(:executable)
    end

    it "skips dotfiles and files without the executable bit" do
      result = discover_gem({"exe/.DS_Store" => "x", "exe/README" => "docs", "exe/widget" => "#!/usr/bin/env ruby\n"},
        executable: %w[exe/.DS_Store exe/widget])
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib exe/widget --help")
    end

    it "shell-escapes a repository-controlled filename" do
      result = discover_gem({"exe/a;touch PWNED;#" => "x"}, executable: ["exe/a;touch PWNED;#"])
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib exe/a\\;touch\\ PWNED\\;\\# --help")
    end

    it "takes the committed mode over the local filesystem bit in a git checkout" do
      root = make_repo(files: {"widget.gemspec" => "x", "exe/committed" => "x", "exe/local" => "x"})
      File.chmod(0o755, File.join(root, "exe/committed"))
      system("git", "-C", root, "init", "-q", "-b", "main", out: File::NULL)
      system("git", "-C", root, "add", "-A", out: File::NULL)
      system("git", "-C", root, "-c", "user.email=t@e.com", "-c", "user.name=T", "commit", "-qm", "f", out: File::NULL)
      File.chmod(0o644, File.join(root, "exe/committed"))
      File.chmod(0o755, File.join(root, "exe/local"))

      result = Reanimator::Discovery.new(Reanimator::Repository.at(root)).run
      expect(result.discovered_commands[:executable]).to eq("ruby -Ilib exe/committed --help")
    end

    def committed_gem(files, modes)
      root = make_repo(files: {"widget.gemspec" => "x"}.merge(files))
      modes.each { |path, mode| File.chmod(mode, File.join(root, path)) }
      system("git", "-C", root, "init", "-q", "-b", "main", out: File::NULL)
      system("git", "-C", root, "add", "-A", out: File::NULL)
      system("git", "-C", root, "-c", "user.email=t@e.com", "-c", "user.name=T", "commit", "-qm", "f", out: File::NULL)
      root
    end

    it "rejects a file committed without the executable bit, whatever the filesystem says" do
      root = committed_gem({"exe/widget" => "x"}, {"exe/widget" => 0o644})
      File.chmod(0o755, File.join(root, "exe/widget"))

      expect(Reanimator::Discovery.new(Reanimator::Repository.at(root)).run.discovered_commands).not_to have_key(:executable)
    end

    it "ignores a directory in exe/, even one holding executables" do
      root = committed_gem({"exe/aaa/tool" => "x", "exe/widget" => "x"}, {"exe/aaa/tool" => 0o755, "exe/widget" => 0o755})

      expect(Reanimator::Discovery.new(Reanimator::Repository.at(root)).run.discovered_commands[:executable])
        .to eq("ruby -Ilib exe/widget --help")
    end

    it "offers the first executable in name order" do
      root = committed_gem({"exe/zeta" => "x", "exe/alpha" => "x"}, {"exe/zeta" => 0o755, "exe/alpha" => 0o755})

      expect(Reanimator::Discovery.new(Reanimator::Repository.at(root)).run.discovered_commands[:executable])
        .to eq("ruby -Ilib exe/alpha --help")
    end

    it "loads the gem through its bundle when there is one" do
      result = discover_gem({"Gemfile" => "gemspec\n", "exe/widget" => "x"}, executable: %w[exe/widget])
      expect(result.discovered_commands[:executable]).to eq("bundle exec exe/widget --help")
    end
  end

  describe "a Rails application with CI" do
    subject(:result) do
      discover(files: {
        "Gemfile" => "gem 'rails'\n",
        "config/application.rb" => "module App\n  class Application < Rails::Application\n  end\nend\n",
        "config/deploy.yml" => "service: app\n",
        ".github/workflows/ci.yml" => <<~YAML
          jobs:
            test:
              strategy:
                matrix:
                  ruby: ["3.2", "3.3"]
              steps:
                - uses: actions/dependency-review-action@v4
        YAML
      })
    end

    it "detects Rails, its deployment surface, the CI matrix, and security controls" do
      expect(result.suggested_profile).to eq(:"rails-app")
      expect(result.in_category(:deployment).map(&:key)).to include(:deploy_deploy)
      expect(Array(result.value(:ci_ruby_matrix))).to eq(%w[3.2 3.3])
      expect(result.in_category(:security_controls).map(&:claim).join).to include("Dependency review")
    end
  end

  describe "a fork" do
    it "detects the fork relationship from an upstream remote" do
      result = discover(
        files: {"Gemfile" => "gem 'rails'\n"},
        upstream: "https://github.com/original/project.git"
      )
      expect(result.fact?(:fork_of)).to be(true)
      expect(result[:fork_of].value).to eq("original/project")
    end
  end

  it "never raises when a repository is empty" do
    expect { discover }.not_to raise_error
    expect(discover.facts).to eq([])
  end

  it "does not crash on files that are not what they seem" do
    workflow = "jobs:\n  t:\n    strategy: \"${{ fromJSON(needs.setup.outputs.strategy) }}\"\n  n:\n    strategy:\n      matrix:\n        ruby: [.nan, .inf, 3.3]\n"
    root = make_repo(files: {"Gemfile" => "source 'x'\n", "package.json" => "[]", "web/package.json" => "{\"scripts\": []}", ".github/workflows/ci.yml" => workflow})
    %w[.ruby-version config/routes.rb].each { |dir| FileUtils.mkdir_p(File.join(root, dir)) }
    result = Reanimator::Discovery.new(Reanimator::Repository.at(root)).run

    expect(result.failures).to eq([])
    expect(result.all(:ci_ruby_matrix).flat_map { |fact| Array(fact.value) }).to contain_exactly("3.3")
  end

  it "records a detector that overflowed the stack, which is not a StandardError" do
    crash(Reanimator::Detectors::Bundler, SystemStackError.new("stack level too deep"))
    expect(discover(files: {"Gemfile" => "source 'x'\n"}).failure(Reanimator::Detectors::Bundler).error)
      .to eq("SystemStackError: stack level too deep")
  end

  it "records a detector that raised, so its missing facts are not read as absent" do
    crash(Reanimator::Detectors::Bundler)
    result = discover(files: {"Gemfile" => "source 'x'\n"})

    expect(result.fact?(:bundler)).to be(false)
    expect(result.failure(Reanimator::Detectors::Bundler).error).to eq("ArgumentError: boom")
    expect(result.failure(Reanimator::Detectors::Commands)).to be_nil
    expect(Reanimator::Reports::Discovery.new(result).render)
      .to include("the Bundler detector failed (ArgumentError: boom); its facts are missing.")
  end

  it "reads a repository named in another case, as a case-insensitive filesystem allows" do
    path = make_repo(files: {"widget.gemspec" => "Gem::Specification.new { |s| s.required_ruby_version = '>= 3.1' }\n"})
    variant = File.join(File.dirname(path), File.basename(path).swapcase)
    skip "the filesystem is case-sensitive" unless File.directory?(variant)

    result = Reanimator::Discovery.new(Reanimator::Repository.at(variant)).run
    expect(result.value(:supported_ruby)).to eq([">= 3.1"])
    expect(Reanimator::Repository.at(variant).glob("*.gemspec")).to eq(["widget.gemspec"])
  end

  it "globs only inside the repository, whatever the root's name holds" do
    root = File.join(make_repo, "br[1]")
    FileUtils.mkdir_p(File.join(root, "sub"))
    File.write(File.join(root, "widget.gemspec"), "")
    repository = Reanimator::Repository.at(File.join(root, "sub"))

    expect(Reanimator::Repository.at(root).glob("*.gemspec")).to eq(["widget.gemspec"])
    outside = %w[/etc/hosts* ../*.gemspec ./../* {/etc/hosts,x} {..,x}/* \\../* link/*]
    File.symlink(make_repo(files: {"SECRET" => "x"}), File.join(root, "sub", "link"))
    # A sibling whose name extends the root's is still outside it.
    FileUtils.mkdir_p("#{root}/sub-evil")
    File.write("#{root}/sub-evil/SECRET", "x")
    File.symlink("../sub-evil/SECRET", File.join(root, "sub", "README"))
    File.symlink("nowhere", File.join(root, "sub", "BROKEN"))
    expect(repository.glob("*")).to eq(["."])
    expect(outside.to_h { |pattern| [pattern, repository.glob(pattern)] }).to eq(outside.to_h { |pattern| [pattern, []] })
    expect(repository.glob("a\0b")).to eq([])
  end

  it "does not count a file reached through a symlink out of the repository" do
    outside = make_repo(files: {"SEC" => "report to x", "dependabot.yml" => "version: 2\n"})
    root = make_repo(files: {"README.md" => "# w", "docs/SECURITY.md" => "inside"})
    File.symlink(File.join(outside, "SEC"), File.join(root, "SECURITY.md"))
    File.symlink(outside, File.join(root, ".github"))
    File.symlink("docs/SECURITY.md", File.join(root, "POLICY.md"))
    repository = Reanimator::Repository.at(root)

    expect(%w[SECURITY.md .github .github/dependabot.yml].map { |file| [repository.exist?(file), repository.read(file)] })
      .to eq([[false, nil], [false, nil], [false, nil]])
    expect([repository.exist?("POLICY.md"), repository.read("POLICY.md")]).to eq([true, "inside"])
    expect(repository.exist?("../#{File.basename(outside)}/SEC")).to be(false)
  end

  it "survives non-UTF-8 files and still detects the ecosystem" do
    path = make_repo(files: {"widget.gemspec" => "x"})
    # A Gemfile with an invalid byte would otherwise make the detector's regex
    # raise, get swallowed, and silently drop the Bundler fact.
    File.binwrite(File.join(path, "Gemfile"), "ruby \xE2 '3.3.0'\nsource 'x'\n")

    result = Reanimator::Discovery.new(Reanimator::Repository.at(path)).run
    expect(result.fact?(:bundler)).to be(true)
  end
end
