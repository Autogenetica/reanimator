# frozen_string_literal: true

# A Bundler config file holds settings a check needs (where the bundle is,
# which groups load) beside source credentials it must never see
# (`bundle config set github.com user:token` stores BUNDLE_GITHUB__COM).
RSpec.describe Reanimator::BundlerConfig do
  let(:written) do
    <<~YAML
      ---
      BUNDLE_PATH: "/bundle"
      BUNDLE_WITHOUT: "development:docs"
      BUNDLE_GITHUB__COM: "x:APPTOKEN"
      BUNDLE_HTTPS://RUBYGEMS__PKG__GITHUB__COM/ORG/: "x:PKGTOKEN"
      BUNDLE_MIRROR__HTTPS://RUBYGEMS__ORG/: "https://mirror.example/MIRRORTOKEN/"
      BUNDLE_SSL_CLIENT_CERT: "/home/u/client.pem"
      BUNDLE_FROZEN: "true"
    YAML
  end

  it "keeps the settings that choose where gems are and which load, and drops everything else" do
    filtered = described_class.filter(written)

    expect(filtered.text).to eq(%(---\nBUNDLE_PATH: "/bundle"\nBUNDLE_WITHOUT: "development:docs"\nBUNDLE_FROZEN: "true"\n))
    expect(filtered.dropped).to eq(4)
  end

  it "keeps no setting it does not know, so a credential under a new name is dropped too" do
    expect(described_class.filter(%(BUNDLE_SOMETHING_NEW: "secret"\nBUNDLE_PATH: "vendor"\n)).text)
      .to eq(%(BUNDLE_PATH: "vendor"\n))
  end

  it "drops a line that is not one setting per line, rather than guess what it continues" do
    filtered = described_class.filter(%(BUNDLE_PATH: "vendor"\n  - x:TOKEN\nBUNDLE_GITHUB__COM:\n  x:TOKEN\n))

    expect(filtered.text).to eq(%(BUNDLE_PATH: "vendor"\n))
    expect(filtered.dropped).to eq(3)
  end

  it "reads a file that is not UTF-8 without raising" do
    expect(described_class.filter("BUNDLE_PATH: \"/b\xFFndle\"\nBUNDLE_X__COM: \"t\"\n".b).text).to start_with("BUNDLE_PATH:")
  end

  # Review of #36: dropping these broke `bundle exec` (a local git override
  # is "not yet checked out") or changed which Gemfile and Bundler ran.
  it "keeps every setting Bundler names, and a local git override that names a directory" do
    dir = make_repo
    text = %(BUNDLE_GEMFILE: "gems.rb"\nBUNDLE_VERSION: "2.6.9"\nBUNDLE_AUTO_INSTALL: "true"\nBUNDLE_PLUGINS: "false"\n) +
      %(BUNDLE_SSL_VERIFY_MODE: "0"\nBUNDLE_DISABLE_LOCAL_BRANCH_CHECK: "true"\nBUNDLE_TRUST___POLICY: "HighSecurity"\n) +
      %(BUNDLE_LOCAL__FOO: "#{dir}"\nBUNDLE_LOCAL__BAR: "../bar"\nBUNDLE_LOCAL__COM: "x:TOKEN"\nBUNDLE_BUILD__COM: "x:TOKEN"\n)

    kept = described_class.filter(text, root: File.join(dir, "app")).text
    FileUtils.mkdir_p(File.join(dir, "bar"))
    with_bar = described_class.filter(text, root: File.join(dir, "app")).text

    expect(kept.lines.size).to eq(8)
    expect(kept).to include(%(BUNDLE_LOCAL__FOO: "#{dir}"), "BUNDLE_TRUST___POLICY").and(satisfy { |t| !t.include?("TOKEN") })
    expect(with_bar).to include(%(BUNDLE_LOCAL__BAR: "../bar"))
    expect(described_class.filter(%(BUNDLE_LOCAL__BAR: "../bar"\n)).text).to be_empty # no root to read it from
  end

  # Review of #36: a NUL byte crashed the setup's quoting, and a 200 MB file
  # was read whole before any check ran.
  it "refuses to read a file too large, too long or holding a NUL byte, so the caller hides it whole" do
    dir = make_repo(files: {"nul" => "BUNDLE_PATH: \"a\0b\"\n", "big" => "x" * (described_class::MAX_BYTES + 1),
                            "long" => "\n" * (described_class::MAX_LINES + 1), "fine" => %(BUNDLE_PATH: "/b"\n)})

    expect(%w[nul big long].map { |name| described_class.read(File.join(dir, name)) }).to all(be_nil)
    expect(described_class.read(File.join(dir, "fine")).text).to eq(%(BUNDLE_PATH: "/b"\n))
    expect(described_class.read(File.join(dir, "missing"))).to be_nil
  end

  it "takes the password out of every URL in a cached git source's config" do
    filtered = described_class.filter_git(%([remote "origin"]\n\turl = https://x:GITTOKEN@gems.example/foo.git\n) +  # trufflehog:ignore - fake credential fixture
      %(\tpushurl = ssh://git@gems.example/foo.git\n[http]\n\textraheader = AUTHORIZATION: basic GITTOKEN\n))

    expect(filtered.text).to eq(%([remote "origin"]\n\turl = https://gems.example/foo.git\n\tpushurl = ssh://git@gems.example/foo.git\n[http]\n))
    expect(filtered.dropped).to eq(2)
  end

  # Review of #36: `**/.bundle/config` skipped hidden directories (.tools,
  # .github, .devcontainer) and a relative BUNDLE_APP_CONFIG.
  it "finds config files in hidden directories and under a relative BUNDLE_APP_CONFIG, never inside .git" do
    root = make_repo(files: {".bundle/config" => "", ".tools/lint/.bundle/config" => "", "ci-bundle/config" => "",
                             "engines/a/ci-bundle/config" => "", ".git/x/.bundle/config" => "", "lib/config" => ""})

    expect(described_class.under(root, app_config: "ci-bundle").map { |path| path.delete_prefix("#{root}/") })
      .to contain_exactly(".bundle/config", ".tools/lint/.bundle/config", "ci-bundle/config", "engines/a/ci-bundle/config")
    expect(described_class.under(root, app_config: "/usr/local/bundle").size).to eq(2)
  end

  # Review of #36: `BUNDLE_APP_CONFIG=ci-bundle bundle config set --local`
  # wrote a config Reanimator's own environment did not name.
  it "finds a config Bundler wrote under a BUNDLE_APP_CONFIG nothing names, by how it starts" do
    root = make_repo(files: {"ci/bundle/config" => %(---\nBUNDLE_X__COM: "x:T"\n), "app/config" => "port: 80\n"})

    expect(described_class.under(root).map { |path| path.delete_prefix("#{root}/") }).to eq(["ci/bundle/config"])
  end

  # Review of #36, round 3: Bundler 4 writes values without quotes, and the
  # caches under such a path were never found.
  it "reads a path however Bundler spelled it" do
    text = %(BUNDLE_PATH: /four\nBUNDLE_CACHE_PATH: "/two"\nBUNDLE_BIN: '/bin'\nBUNDLE_JOBS: "4"\n)
    expect(places(text)).to include("/four", "/two").and satisfy { |found| found.none? { |place| place.include?("bin") } }
    expect(places("BUNDLE_PATH: vendor\n")).to eq([])
    expect(described_class.install_paths("/no/such/config")).to eq([])
  end

  def places(text, **options)
    path = File.join(make_repo, "config")
    File.binwrite(path, text)
    described_class.install_paths(path, **options)
  end

  # Review of #36, round 13: Bundler reads more than it writes, and a path it
  # alone could read was not searched.
  it "finds every place the running Bundler would read, however the config is written" do
    require "bundler/yaml_serializer"
    [%(BUNDLE_PATH: "../x"), %( BUNDLE_PATH: "../x"), "BUNDLE_PATH: ../x#y", %(BUNDLE_PATH: "../x#y"), %(BUNDLE_PATH: "../x" # note), %(BUNDLE_PATH: "#x"), "BUNDLE_PATH:   ../x", "BUNDLE_PATH: ../x ",
      %(BUNDLE_PATH: '../x'), %(BUNDLE_PATH: "../x), %(BUNDLE_PATH: ../caf\xE9), "#{"# note\n" * 5000}BUNDLE_PATH: ../x", "# \0\nBUNDLE_PATH: ../x", "BUNDLE_PATH: ../a\r\nBUNDLE_PATH: ../x\r\n"].each do |text|
      read = Bundler::YAMLSerializer.load(text.b)["BUNDLE_PATH"]
      expect(read.to_s).not_to eq(""), text
      expect(places(text, roots: ["/app/caf\u00e9"])).to include(File.expand_path(read, "/app/caf\u00e9".b)), text[-40..]
    end
  end

  it "does not take a config it cannot search for one that names nothing" do
    expect(places("#" * (described_class::MAX_SEARCHED + 1))).to be_nil
    expect(places((0..described_class::MAX_PLACES).map { |n| "BUNDLE_PATH: /p#{n}\n" }.join)).to be_nil
    allow(File).to receive(:binread).and_raise(Errno::EACCES)
    expect(places("BUNDLE_PATH: /x\n")).to be_nil
  end

  it "reads a relative path from each directory that may hold the Gemfile" do
    expect(places(%(BUNDLE_PATH: "../shared"\n), roots: ["/app", "/other/x"])).to include("/shared", "/other/shared")
    expect(places("BUNDLE_PATH: ~nosuchuser/x\n", roots: ["/app"])).to eq([])
  end

  it "takes a whole password, @ and all, and keeps the user that is part of an ssh address" do
    text = "url = https://u:p@TOKEN@h/x\nurl = https://TOKEN@h/x\nurl = ssh://git@h/x\nurl = ssh://git:TOKEN@h/x\nurl = https://h/a@b\n" # trufflehog:ignore - fake credential fixture
    expect(described_class.filter_git(text).text)
      .to eq("url = https://h/x\nurl = https://h/x\nurl = ssh://git@h/x\nurl = ssh://git@h/x\nurl = https://h/a@b\n")
  end

  # Review of #36, round 4: Bundler 4 had settings this list did not.
  it "keeps every setting the running Bundler names" do
    require "bundler"
    named = %i[BOOL_KEYS NUMBER_KEYS ARRAY_KEYS STRING_KEYS].flat_map { |list| Bundler::Settings.const_get(list) }
    expect(named - described_class::SETTINGS).to be_empty
    four = %(BUNDLE_LOCKFILE: "alt.lock"\nBUNDLE_SIMULATE_VERSION: "4.0.0"\nBUNDLE_COOLDOWN: "7"\n) # whatever version runs here
    expect(described_class.filter(four).text).to eq(four)
  end

  it "drops a local override that names a user who does not exist" do
    expect(described_class.filter(%(BUNDLE_LOCAL__X: "~nosuchuser/x"\nBUNDLE_JOBS: "4"\n), root: "/").text).to eq(%(BUNDLE_JOBS: "4"\n))
  end

  it "finds a relative app config however it is written" do
    root = make_repo(files: {"a/.ci/config" => "# Bundler's\n", "b/config" => "x"})
    %w[.ci ./.ci .ci/ x/../.ci].each do |spelling|
      expect(described_class.under(root, app_config: spelling)).to eq([File.join(root, "a/.ci/config")])
    end
    expect(described_class.under(root, app_config: "../b")).to eq([])
  end

  # Review of #36, round 7: Bundler keeps its plugins' sources beside a
  # config, and names a clone after the repository, leading dot and all.
  it "finds the git sources of plugins, and of a repository whose name starts with a dot" do
    dir = make_repo(files: %w[cache/bundler/git/.dot-1 plugin/cache/bundler/git/p-1 plugin/ruby/3.4.0/cache/bundler/git/q-1].to_h { |path| ["#{path}/config", "x"] })
    expect(described_class.git_caches_in(dir).size).to eq(3)
  end

  it "takes a loop of links for a directory with nothing in it, and finds what is beside it" do
    git = {"config" => "x", "HEAD" => "ref"}.transform_keys { |name| "p/vendor/cache/g-1/#{name}" }
    dir = make_repo(files: {"ruby/3.4.0/cache/bundler/git/a-1/config" => "x", "p/.bundle/config" => "BUNDLE_X__COM: T\n", **git})
    {"cache" => "cache", "ruby/loop" => "loop", "q" => "q", "p/loop" => "loop", "ruby/3.4.0/cache/bundler/git/bad" => "bad"}.each { |link, target| File.symlink(target, "#{dir}/#{link}") }
    expect(described_class.git_caches_in(dir)).to eq(["#{dir}/ruby/3.4.0/cache/bundler/git/a-1/config"])
    expect(described_class.repositories_in(dir)).to include("#{dir}/p/vendor/cache/g-1/config")
    expect(described_class.configs_in(dir)).to eq(["#{dir}/p/.bundle/config"])
  end

  it "finds every git repository in a tree, a nested checkout's included" do
    root = make_repo(files: {"vendor/cache/foo-abc/config" => "x", "vendor/cache/foo-abc/HEAD" => "ref", "docs/config" => "x",
                             "other/.git/config" => "x", "other/.git/HEAD" => "ref", "other/.git/config.worktree" => "x", "v/cache/bundler/git/a-1/config" => "x"})
    expect(described_class.git_caches_under(root).map { |path| path.delete_prefix("#{root}/") })
      .to contain_exactly("vendor/cache/foo-abc/config", "other/.git/config", "other/.git/config.worktree", "v/cache/bundler/git/a-1/config")
  end

  it "takes a file name that is not text for a name" do
    root = make_repo
    odd = File.join(root.b, "caf\xE9".b)
    begin
      Dir.mkdir(odd)
    rescue SystemCallError
      skip "this filesystem takes only text for a name"
    end
    File.write(File.join(odd, "config"), "BUNDLE_X__COM: token\n")

    expect(described_class.under(root).size).to eq(1)
  end
end
