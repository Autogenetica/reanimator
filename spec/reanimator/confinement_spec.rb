# frozen_string_literal: true

# Section 12 and ADR-010: an executed check is confined to its disposable
# workspace where the host can prove it, refused where the posture requires
# it and it cannot be proven, and run unconfined - and said so - only where
# confinement is best effort.
RSpec.describe Reanimator::Confinement do
  def posture(name) = Reanimator::SecurityPosture[name]

  def proven = ->(_net) { described_class::Proof.new(backend: Reanimator::Confinement::Linux) }

  def unproven(why = "unprivileged user namespaces are unavailable")
    ->(_net) { described_class::Proof.new(failure: why) }
  end

  describe ".for" do
    it "confines when the host proves it, whatever the posture" do
      %i[strict local balanced custom].each do |name|
        decision = described_class.for(posture(name), proof: proven)

        expect(decision).to be_confined
        expect(decision.backend).to eq(Reanimator::Confinement::Linux)
        expect(decision.reason).to include("confined to its workspace")
      end
    end

    it "refuses under strict and local when confinement cannot be proven, saying why" do
      %i[strict local].each do |name|
        decision = described_class.for(posture(name), proof: unproven)

        expect(decision).to be_refused
        expect(decision.reason).to eq("the #{name} posture requires checks confined to their workspace and this " \
          "runner cannot prove it (unprivileged user namespaces are unavailable)")
      end
    end

    it "runs balanced and custom unconfined when it cannot be proven, and says what that means" do
      %i[balanced custom].each do |name|
        decision = described_class.for(posture(name), proof: unproven("no Linux namespaces on arm64-darwin"))

        expect(decision).not_to be_refused
        expect(decision).not_to be_confined
        expect(decision.reason).to eq("not confined (no Linux namespaces on arm64-darwin): checks ran as you, " \
          "able to read your home directory and write outside their copy")
      end
    end

    it "requires confinement under any posture once the contract declares secret paths to hide" do
      secrets = Reanimator::Secrets.new(paths: ["~/.aws"])
      decision = described_class.for(posture(:balanced), secrets: secrets, proof: unproven)

      expect(decision).to be_refused
      expect(decision.reason).to include("contract's secret paths (security.secrets.paths) requires checks confined")
    end

    it "does not require it for secret environment names, which need no confinement to drop" do
      secrets = Reanimator::Secrets.new(env: ["AWS_PROFILE"])

      expect(described_class.for(posture(:balanced), secrets: secrets, proof: unproven)).not_to be_refused
    end

    it "asks the probe for the network setting the run will use" do
      asked = []
      described_class.for(posture(:strict), net: true, proof: ->(net) { asked << net and proven.call(net) })

      expect(asked).to eq([true])
    end
  end

  describe ".proof" do
    around do |example|
      described_class.instance_variable_set(:@proofs, nil)
      example.run
      described_class.instance_variable_set(:@proofs, nil)
    end

    it "probes once per process and network setting, and trusts nothing it did not prove" do
      allow(Reanimator::Confinement::Linux).to receive(:unproven).and_return("the root filesystem was writable")

      2.times { expect(described_class.proof(false).failure).to eq("the root filesystem was writable") }
      described_class.proof(true)

      expect(Reanimator::Confinement::Linux).to have_received(:unproven).with(net: false).once
      expect(Reanimator::Confinement::Linux).to have_received(:unproven).with(net: true).once
    end

    it "names no backend at all when the probe fails" do
      allow(Reanimator::Confinement::Linux).to receive(:unproven).and_return("a background process outlived its check")

      expect(described_class.proof(false).backend).to be_nil
    end
  end

  describe Reanimator::Confinement::Linux do
    describe ".layout" do
      let(:home) { make_repo(files: {"toolchain/bin/ruby" => "", ".gem/credentials" => "token", ".aws/config" => "x"}) }
      let(:workspace) { make_repo }
      let(:env) { {"HOME" => home, "PATH" => "/usr/bin"} }

      def layout(secrets: Reanimator::Secrets.none, keep: [])
        described_class.layout(workspace: workspace, env: env, secrets: secrets, keep: keep)
      end

      it "binds back toolchain directories under home, and nothing beside them" do
        plan = layout(keep: [File.join(home, "toolchain"), File.join(home, "toolchain/bin"), "/usr/local"])

        expect(plan[:home]).to eq(File.realpath(home))
        expect(plan[:keep]).to eq([File.join(File.realpath(home), "toolchain")])
      end

      it "hides declared secrets, reading ~/ as home, and never keeps a toolchain inside one" do
        secrets = Reanimator::Secrets.new(paths: ["~/.aws", "/nonexistent/secret"])
        plan = layout(secrets: secrets, keep: [File.join(home, ".aws")])

        expect(plan[:hidden]).to include(File.join(File.realpath(home), ".aws"))
        expect(plan[:hidden]).not_to include("/nonexistent/secret")
        expect(plan[:keep]).to be_empty
      end

      it "never hides the workspace or a directory holding it, which would leave the check nothing to run in" do
        parent = File.dirname(File.realpath(workspace))
        plan = layout(secrets: Reanimator::Secrets.new(paths: [parent, workspace, "/"]))

        expect(plan[:hidden] - described_class.docker_sockets).to be_empty
      end

      it "masks /tmp and /var/tmp, never the whole root as home" do
        plan = described_class.layout(workspace: workspace, env: {"HOME" => "/"}, secrets: Reanimator::Secrets.none, keep: [])

        expect(plan[:scratch]).to include("/tmp")
        expect(plan[:home]).to be_nil
      end
    end

    describe ".toolchain" do
      it "keeps the running Ruby and its gem directories, and a version manager's root behind its shims" do
        paths = described_class.toolchain({"PATH" => "/home/u/.rbenv/shims:/usr/bin", "GEM_HOME" => "/home/u/.gem/ruby/3.4.0"})

        expect(paths).to include(RbConfig::CONFIG["prefix"], *Gem.path, "/home/u/.gem/ruby/3.4.0", "/home/u/.rbenv")
        expect(paths).not_to include("/home/u/.gem", "/home/u/.rbenv/shims")
      end
    end

    describe ".script" do
      it "drops to the invoking user in a second namespace, so the masks it made are locked" do
        layout = {workspace: "/w", scratch: ["/tmp"], home: "/home/u", keep: [], sealed: [], hidden: []}
        script = described_class.script(layout, Reanimator::ResourceLimits.default)

        expect(script).to end_with("exec prlimit --nproc=512:512 unshare --user --mount " \
          "--map-user=#{Process.uid} --map-group=#{Process.gid} -- \"$@\"")
        expect(script).to include("mount -t proc proc /proc")
      end
    end
  end

  # Needs a host with unprivileged user namespaces that allow mounts.
  # Elsewhere it shows as pending, so a green run never hides that
  # confinement went untested. Where they exist, the probe must pass: a
  # property it cannot prove fails here rather than pending.
  describe "real confinement" do
    before do
      skip "no unprivileged mount namespaces on #{RUBY_PLATFORM}" unless namespaces?
    end

    def namespaces?
      RUBY_PLATFORM.include?("linux") &&
        system("unshare", "--user", "--map-root-user", "--mount", "true", out: File::NULL, err: File::NULL)
    end

    let(:home) { make_repo(files: {"credentials" => "token"}) }
    let(:workspace) { make_repo(files: {"secret.key" => "token"}) }
    let(:secrets) { Reanimator::Secrets.new(paths: [File.join(workspace, "secret.key")], env: ["CI"]) }

    def confined(command, net: false)
      env = Reanimator::CheckEnvironment.for(Reanimator::CheckEnvironment.base.merge("HOME" => home,
        "REANIMATOR_GITHUB_TOKEN" => "token", "CI" => "true"), drop: secrets.env)
      prefix = Reanimator::Confinement::Linux.prefix(workspace: workspace, env: env, secrets: secrets,
        limits: Reanimator::ResourceLimits.default, net: net)
      Reanimator::BoundedCommand.run(command, chdir: workspace, timeout: 20, env: env, prefix: prefix,
        rlimits: Reanimator::ResourceLimits.default.spawn_options)
    end

    it "proves every property before it is trusted" do
      expect(described_class::Linux.unproven(net: false)).to be_nil
      expect(described_class::Linux.unproven(net: true)).to be_nil
    end

    it "lets a check write its workspace and nothing it can reach outside it" do
      outside = make_repo
      result = confined("touch inside && touch #{outside}/escaped; touch $HOME/planted; touch /etc/planted; echo done")

      expect(result.output).to include("done")
      expect(File.exist?(File.join(workspace, "inside"))).to be(true)
      expect(Dir.children(outside)).to be_empty
      expect(Dir.children(home)).to eq(["credentials"])
    end

    it "hides home, declared secrets and variables outside the allowlist" do
      result = confined('cat "$HOME/credentials" secret.key 2>/dev/null; echo "token=${REANIMATOR_GITHUB_TOKEN:-none} ci=${CI:-none}"')

      expect(result.output).not_to include("token\n")
      expect(result.output).to include("token=none ci=none")
    end

    it "leaves nothing running once the check ends" do
      confined("(sleep 1; touch late) >/dev/null 2>&1 &")
      sleep 2

      expect(File.exist?(File.join(workspace, "late"))).to be(false)
    end

    it "cannot be undone from inside" do
      result = confined('umount "$HOME" 2>/dev/null && echo lifted; ' \
        'unshare --user --map-root-user --mount sh -c "umount $HOME || mount -o remount,rw /" 2>/dev/null && echo lifted; echo checked')

      expect(result.output).to include("checked")
      expect(result.output).not_to include("lifted")
    end

    it "denies the network in the same prefix when egress is denied" do
      result = confined(Reanimator::EgressControl::LOOPBACK_ONLY, net: true)

      expect(result).to be_success
    end
  end
end
