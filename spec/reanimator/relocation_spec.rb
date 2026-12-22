# frozen_string_literal: true

# Review of #36, round 3: configs that pointed into the checkout were moved to
# the copy, but variables (direnv's GEM_HOME) and paths that reached the
# checkout through a link were not, so ordinary projects stopped running.
RSpec.describe Reanimator::Relocation do
  let(:root) { File.realpath(make_repo(files: {"vendor/bundle/gem.rb" => "", "a" => ""})) }
  let(:link) { File.join(File.realpath(make_repo), "link").tap { |path| File.symlink(root, path) } }
  let(:relocation) { described_class.new(from: root, to: "/copy") }

  it "moves a path that names the checkout, or a place in it that may not exist yet" do
    expect(relocation.path(root)).to eq("/copy")
    expect(relocation.path("#{root}/vendor/bundle")).to eq("/copy/vendor/bundle")
    expect(relocation.path("#{root}/not/there/yet")).to eq("/copy/not/there/yet")
    expect(relocation.path("#{root}/vendor/../a")).to eq("/copy/a")
  end

  it "leaves every other path as it was written" do
    ["vendor/bundle", "#{root}-other/bin", "#{root}/../elsewhere", "/", "/usr/bin", "", "~/x"].each do |path|
      expect(relocation.path(path)).to eq(path)
    end
  end

  it "knows the checkout through a link, whichever of the two names it was given" do
    expect(relocation.path("#{link}/vendor/bundle")).to eq("/copy/vendor/bundle")
    expect(relocation.path("#{link}/not/there")).to eq("/copy/not/there")
    through = described_class.new(from: link, to: "/copy")
    expect(through.path("#{link}/a")).to eq("/copy/a")
    expect(through.path("#{root}/a")).to eq("/copy/a")
  end

  # Review of #36, round 4: a link out is left out of the copy, so a shared
  # vendor/bundle moved there named nothing.
  it "names what a link out of the checkout leads to, and moves one that stays inside" do
    shared = File.realpath(make_repo(files: {"ruby/x" => ""}))
    File.symlink(shared, File.join(root, "shared"))
    File.symlink("#{root}/vendor", File.join(root, "inside")) # absolute, so the copy has no such link

    expect(relocation.path("#{root}/shared/ruby")).to eq("#{shared}/ruby")
    expect(relocation.path("#{root}/shared/later")).to eq("#{shared}/later")
    expect(relocation.path("#{root}/inside/bundle")).to eq("/copy/vendor/bundle")
  end

  it "takes a path that is not text, and keeps each string's encoding" do
    odd = "#{root}/caf\xE9"
    expect(relocation.path(odd)).to eq("/copy/caf\xE9")
    moved = relocation.environment("RUBYOPT" => "-I#{odd}:#{root}/b -W0", "PATH" => "#{odd}:/bin")
    expect(moved).to eq("RUBYOPT" => "-I/copy/caf\xE9:/copy/b -W0", "PATH" => "/copy/caf\xE9:/bin")
    expect(moved.values.map(&:encoding)).to all(eq(Encoding::UTF_8))
  end

  it "moves each path in a list or an option, and nothing else in the environment" do
    moved = relocation.environment("PATH" => "#{root}/bin:/usr/bin::bin", "GEM_HOME" => "#{root}/.direnv/ruby",
      "GEM_PATH" => "/gems:#{root}/g", "RUBYLIB" => "/x:#{root}/lib", "RUBYOPT" => "-W0 -I#{root}/lib -r #{root}/x -rset",
      "LANG" => "C", "HOME" => "/home/u", "EMPTY" => "", "GONE" => nil)

    expect(moved).to eq("PATH" => "/copy/bin:/usr/bin::bin", "GEM_HOME" => "/copy/.direnv/ruby", "GEM_PATH" => "/gems:/copy/g",
      "RUBYLIB" => "/x:/copy/lib", "RUBYOPT" => "-W0 -I/copy/lib -r /copy/x -rset", "LANG" => "C", "HOME" => "/home/u", "EMPTY" => "", "GONE" => nil)
  end
end
