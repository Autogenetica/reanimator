# frozen_string_literal: true

require "open3"

# Review of #36, round 13: Thor asks `stty` and `tput` how wide the terminal
# is, through PATH, and `bin` there is the repository's.
RSpec.describe Reanimator::CLI do
  it "prints help without running a program to measure the terminal" do
    root = make_repo(files: {"ran" => ""})
    FileUtils.mkdir_p("#{root}/bin")
    %w[stty tput].each do |tool|
      File.write("#{root}/bin/#{tool}", "#!/bin/sh\necho #{tool} >> #{root}/ran\n")
      File.chmod(0o755, "#{root}/bin/#{tool}")
    end
    lib = File.expand_path("../../lib", __dir__)
    env = {"PATH" => "bin:#{ENV["PATH"]}", "THOR_COLUMNS" => nil}
    [%w[help], %w[help repair]].each do |arguments|
      output, status = Open3.capture2e(env, RbConfig.ruby, "-I", lib, File.expand_path("../../exe/reanimator", __dir__), *arguments, chdir: root)
      expect(status).to be_success, output
      expect(output).to include("reanimator")
    end
    expect(File.read("#{root}/ran")).to eq("")
  end
end
