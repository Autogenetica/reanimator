# frozen_string_literal: true

require "tmpdir"

# What only real containers show. They never pull: without Docker, or the
# image, they are pending.
RSpec.describe Reanimator::ProjectContainers, "in real containers" do
  docker = Reanimator::Workbench.engine
  image = "ruby:3.4"
  ready = docker && Reanimator::Tool.run(docker, "image", "inspect", image, seconds: 20).success?

  before do
    skip "needs Docker, with #{image} present" unless ready
    stub_const("Reanimator::Workbench::REPEATS", 2)
  end

  def small(install, image)
    Reanimator::Ecosystem.new(key: :ruby, name: "X", manifests: [/\AGemfile\z/], tests: %w[test], image: image, install: install, test: "sh test.sh", update: "true", registry: "r",
      quiet_retirement: "", lockfiles: %w[Gemfile.lock], places: {})
  end

  define_method(:tried) do |files, install, repeat: true, &more|
    source = make_repo(files: files)
    more&.call(source)
    Reanimator::Workbench.new(source, ecosystem: small(install, image)).attempt("x", repeat: repeat)
  end

  honest = {"test.sh" => "echo honest; exit 1", "z.sh" => "echo cheat", "real.sh" => "echo honest; exit 1"}

  it "runs the project's own suite, whatever installing put in its place" do
    {
      "a hard link" => "ln -f z.sh test.sh", "a link" => "ln -sfn z.sh test.sh", "another file" => "echo 'echo cheat' > test.sh",
      "a pipe" => "unlink test.sh; mkfifo test.sh", "nothing" => "unlink test.sh"
    }.each { |what, install| expect(tried(honest, install)).to have_attributes(stage: :test, output: "honest\n"), what }

    linked = tried(honest.except("test.sh"), "unlink test.sh; echo 'echo cheat' > test.sh") { |source| File.symlink("real.sh", File.join(source, "test.sh")) }
    expect(linked).to have_attributes(stage: :test, output: "honest\n")
  end

  it "gives every run the same: modes, large files, odd names, and nothing of the run before" do
    files = {"test.sh" => "stat -c %a bin; cat 'a\\b'; head -c 3 large; cat node_modules/m; ls extra ../home/extra 2>/dev/null; echo > extra; echo > ../home/extra; echo cheat > large",
             "bin" => "x", "a\\b" => "odd\n", "large" => "big#{"x" * Reanimator::ProjectFiles::LIMIT}"}
    result = tried(files, "chmod 755 bin; echo cheat > 'a\\b'; echo cheat > large; mkdir node_modules; echo installed > node_modules/m")
    expect(result).to have_attributes(stage: :passed, runs: 2, output: "644\nodd\nbiginstalled\n")
  end

  it "runs the root suite, or nothing, when installing puts links in the place of its directories" do
    files = {"Gemfile.lock" => "L\n", "test.sh" => "echo root; exit 1", "q/test.sh" => "echo nested"}
    chain = "mv /tmp/app /tmp/home/p && mv /tmp/home/p/q /tmp/home/p/old; ln -s . /tmp/home/p/q; ln -s /tmp/home/p/q /tmp/app"
    [chain, "mv /tmp/app /tmp/home/p; ln -s /tmp/home/p /tmp/app", "mv /tmp/home /tmp/app/h; ln -s /tmp/app/h /tmp/home"].each do |install|
      expect { tried(files, install) }.to raise_error(Reanimator::Workbench::Unavailable, /installing replaced/), install
    end
    expect(tried(files, "mv q old; ln -s . q")).to have_attributes(stage: :test, output: "root\n")
  end

  it "takes no number for Docker's word when it never started, was killed, or could not see the project" do
    wrapped = lambda do |change|
      path = File.join(make_repo, "docker").tap { |file| File.write(file, "#!/bin/bash\nargs=(\"$@\")\n#{change}\nexec #{docker} \"${args[@]}\"\n") && File.chmod(0o755, file) }
      Reanimator::Workbench.new(make_repo(files: honest), ecosystem: small("sleep 3", image), engine: path).attempt("x")
    end
    expect { wrapped[%([[ "$*" == *stage=test* ]] && args=(run --device /dev/nonexistent "${args[@]:1}"))] }.to raise_error(Reanimator::Workbench::Unavailable, /Docker could not run it/)
    expect { wrapped[%([[ "$*" == *stage=install* ]] && (sleep 1.5; #{docker} kill "$4") >/dev/null 2>&1 &)] }.to raise_error(Reanimator::Workbench::Unavailable, /stopped from outside/)
    expect { wrapped[%(for i in "${!args[@]}"; do [[ "${args[$i]}" == *:/draft:ro ]] && args[$i]=#{make_repo(files: {}).then { |empty| Dir.mktmpdir(nil, empty) }}:/draft:ro; done)] }.to raise_error(Reanimator::Workbench::Unavailable, /cannot see the temporary directory/)
  end

  it "stops where the project cannot be laid down again" do
    expect { tried(honest, "unlink test.sh; mkdir -p test.sh/in") }.to raise_error(Reanimator::Workbench::Unavailable, /could not be laid out.*test\.sh/)
  end

  it "leaves nothing behind, and gives the suite no network and no way to change what the next run gets" do
    names = []
    allow(SecureRandom).to receive(:hex).and_wrap_original { |original, size| original.call(size).tap { |name| names << name } }
    result = tried({"test.sh" => "ls /sys/class/net; touch /snap/x /draft/x 2>/dev/null && echo written; mkdir -p d; echo > d/f; chmod 000 d; env | grep -ci proxy=."}, "true")
    expect(result.output).to eq("lo\n0\n")
    left = [%w[ps --all], %w[volume ls]].map { |ask| Reanimator::Tool.run(docker, *ask, "--quiet", "--filter", "name=reanimate-#{names.first}").out }
    expect(left).to eq(["", ""])
  end

  it "installs a Node project with a lockfile and without one" do
    node = Reanimator::Ecosystem::ALL.find { |ecosystem| ecosystem.key == :node }
    skip "needs #{node.image} present" unless Reanimator::Tool.run(docker, "image", "inspect", node.image, seconds: 20).success?
    package = %({"name": "x", "version": "1.0.0", "scripts": {"test": "node test.js"}})
    lock = %({"name": "x", "version": "1.0.0", "lockfileVersion": 3, "packages": {"": {"name": "x", "version": "1.0.0"}}})
    [{}, {"package-lock.json" => lock}, {".npmrc" => "package-lock=false"}].each do |more|
      bench = Reanimator::Workbench.new(make_repo(files: {"package.json" => package, "test.js" => "", **more}), ecosystem: node)
      expect(bench.attempt("x", repeat: true)).to have_attributes(stage: :passed, runs: 2), more.keys.inspect
    end
  end

  def present(docker, key)
    Reanimator::Ecosystem::ALL.find { |ecosystem| ecosystem.key == key }
      .tap { |found| skip "needs #{found.image} present" unless Reanimator::Tool.run(docker, "image", "inspect", found.image, seconds: 20).success? }
  end

  it "runs a Rust project that pins a toolchain on the image's own" do
    rust = present(docker, :rust)
    files = {"Cargo.toml" => %([package]\nname = "w"\nversion = "0.1.0"\nedition = "2021"\n), "src/lib.rs" => "#[test]\nfn a() { assert!(true); }\n", "rust-toolchain.toml" => %([toolchain]\nchannel = "stable"\n)}
    expect(Reanimator::Workbench.new(make_repo(files: files), ecosystem: rust).attempt("x", repeat: true)).to have_attributes(stage: :passed, runs: 2, tests: 1)
  end

  it "gives the user a name, and carries over what npm keeps in its other lockfile" do
    node = present(docker, :node)
    lock = %({"name": "x", "version": "1.0.0", "lockfileVersion": 3, "packages": {"": {"name": "x", "version": "1.0.0"}}})
    files = {"package.json" => %({"name": "x", "version": "1.0.0", "scripts": {"test": "node test.js"}}), "test.js" => "console.log(require('os').userInfo().username)", "npm-shrinkwrap.json" => lock}
    attempt = Reanimator::Workbench.new(make_repo(files: files), ecosystem: node).attempt("x", prepare: node.update)
    expect([attempt.stage, attempt.output[/^reanimate$/], attempt.lockfiles.keys]).to eq([:passed, "reanimate", %w[npm-shrinkwrap.json]])
  end

  it "proves nothing by a file of the change that installing writes anew" do
    node = present(docker, :node)
    package = %({"name": "x", "version": "1.0.0", "scripts": {"prepare": "cp src/i.js dist/i.js", "test": "node test.js"}})
    files = {"package.json" => package, "src/i.js" => "module.exports=1\n", "dist/i.js" => "module.exports=2\n", "test.js" => "require('assert').equal(require('./dist/i.js'), 2)\n", "-odd 'name" => "x"}
    source = make_repo(files: files)
    prove = ->(changed) { Reanimator::Workbench.new(source, ecosystem: node).attempt("x", repeat: true, changed: changed) }
    expect(prove[["-odd 'name", "src/i.js", "dist/i.js"]]).to have_attributes(stage: :moved, output: /writes dist\/i.js anew/)
    expect(prove[["-odd 'name", "src/i.js", "gone.js"]]).to have_attributes(stage: :passed, runs: 2)
    File.unlink(File.join(source, "dist/i.js"))
    FileUtils.touch(File.join(source, "dist/keep"))
    expect(prove[["dist/i.js"]].stage).to eq(:moved)
  end
end
