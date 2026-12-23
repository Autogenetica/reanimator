# frozen_string_literal: true

# ADR-010, decision 1 as amended: a repository's code never runs as the user,
# unconfined, unless the user said so for that run. These go through the CLI,
# since the permission is the user's to give there and nowhere else.
RSpec.describe "running checks where they cannot be confined" do
  before do
    Reanimator.configuration = nil
    unconfinable("no namespaces in this spec")
  end

  let(:ran) { File.join(make_repo, "ran") }

  def contract(extra = "")
    "version: 1\nintent: maintain\nprofile: generic\n#{extra}acceptance:\n  checks:\n" \
      "    - {id: runs, claim: c, run: \"echo ran >> #{ran}; false\", required: true}\n"
  end

  def cli(*arguments)
    status = 0
    output = StringIO.new
    before = $stdout
    $stdout = output
    begin
      Reanimator::CLI.start(arguments)
    rescue SystemExit => e
      status = e.status
    ensure
      $stdout = before
    end
    [output.string, status]
  end

  def family
    make_portfolio({"widget" => {"widget.gemspec" => "Gem::Specification.new { |s| s.name = 'widget' }", "lib/widget.rb" => "x"},
                    "widget-examples" => {"Gemfile" => "gem 'widget'", "bin/smoke" => "#!/bin/sh\necho ran >> #{ran}\n"}}).tap { |paths| File.chmod(0o755, "#{paths.last}/bin/smoke") }
  end

  it "starts no check from any command, says why, and needs a human" do
    path = make_repo(files: {".reanimator.yml" => contract("autonomy:\n  repair: allowed\n")})
    {["baseline", path, "--execute"] => 2, ["portfolio", path, "--execute"] => 2, ["repair", path] => 2, ["commission"] => 1}.each do |command, expected|
      output, status = cli(*command)
      expect(output).to include("cannot prove that checks are confined to their workspace (no namespaces in this spec); --allow-unconfined runs them anyway"), command.first
      expect(status).to eq(expected), command.first
    end
    output, = cli("gates", *family, "--execute")
    expect(output).to include("--allow-unconfined runs them anyway").and include("Mode: not executed")
    expect(File.exist?(ran)).to be(false)
  end

  it "runs them for every one of those commands once the user allows it, and says so" do
    path = make_repo(files: {".reanimator.yml" => contract("autonomy:\n  repair: allowed\n")})
    [["baseline", path, "--execute"], ["portfolio", path, "--execute"], ["repair", path], ["gates", *family, "--execute"]].each do |command|
      Reanimator.configuration = nil
      FileUtils.rm_f(ran)
      output, = cli(*command, "--allow-unconfined")
      expect(output).to include("not confined (no namespaces in this spec)"), command.first
      expect(File.exist?(ran)).to be(true), command.first
    end
    Reanimator.configuration = nil
    expect(cli("commission", "--allow-unconfined").first).to include("Readiness: READY")
  end

  it "lasts for the run it was given to, and is never the repository's or the environment's to give" do
    stub_const("ENV", ENV.to_h.merge("REANIMATOR_ALLOW_UNCONFINED" => "true", "ALLOW_UNCONFINED" => "true"))
    Reanimator.configuration = nil
    path = make_repo(files: {".reanimator.yml" => contract})
    expect(Reanimator.baseline(path, execute: true)).to be_execution_refused

    ["allow_unconfined: true\n", "security:\n  posture: balanced\n  allow_unconfined: true\n"].each do |extra|
      declared = make_repo(files: {".reanimator.yml" => contract(extra)})
      begin
        expect(Reanimator.baseline(declared, execute: true)).to be_execution_refused
      rescue Reanimator::Error
        nil # refused as a contract, which is as good
      end
    end
    expect(File.exist?(ran)).to be(false)
  end

  it "does not run a check that must be confined, whatever the user allows" do
    ["security: {posture: local}\n", "security:\n  secrets:\n    paths: [/etc/key]\n"].each do |security|
      output, status = cli("baseline", make_repo(files: {".reanimator.yml" => contract(security)}), "--execute", "--allow-unconfined")
      expect(output).to include("--allow-unconfined does not change that")
      expect(status).to eq(2)
    end
    expect(File.exist?(ran)).to be(false)
  end

  it "changes nothing for a run that executes nothing" do
    path = make_repo(files: {".reanimator.yml" => contract})
    expect(cli("baseline", path).first).to include("read-only (planned)")
    expect(cli("baseline", path, "--allow-unconfined").first).to include("read-only (planned)")
    expect(File.exist?(ran)).to be(false)
  end
end
