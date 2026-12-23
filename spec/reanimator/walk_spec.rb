# frozen_string_literal: true

# Review of #36, round 14: a large checkout was walked again for each search
# of it and for each check.
RSpec.describe Reanimator::Walk do
  it "walks the checkout once a run, by either of its names, and anything else each time" do
    root = File.realpath(make_repo(files: {".bundle/config" => ""}))
    link = "#{File.realpath(make_repo)}/link"
    File.symlink(root, link)
    walks = 0
    find = ->(tree, *search) { described_class.fetch(tree, *search) { ["#{tree}/found #{walks += 1}"] } }

    described_class.remember(link) do
      expect(2.times.map { find.call(root, :a) }).to eq([["#{root}/found 1"]] * 2)
      find.call(root, :a) << "changed"
      expect(find.call(root, :a)).to eq(["#{root}/found 1"])
      expect(find.call(link, :a)).to eq(["#{link}/found 2"])
      expect(find.call(root, :b)).to eq(["#{root}/found 3"])
      expect(2.times.map { find.call("/copy", :a) }).to eq([["/copy/found 4"], ["/copy/found 5"]])
    end
    expect(find.call(root, :a)).to eq(["#{root}/found 6"]) # nothing outlives the run
  end

  it "leaves nothing kept when runs in two threads overlap" do
    first_in, second_in, first_out = 3.times.map { Queue.new }
    first = Thread.new { described_class.remember("/a") { first_in << 1 and second_in.pop } and first_out << 1 }
    second = Thread.new do
      first_in.pop
      described_class.remember("/b") { second_in << 1 and first_out.pop }
      %w[/a /b].flat_map { |root| 2.times.flat_map { |n| described_class.fetch(root, :x) { ["#{root}#{n}"] } } }
    end
    first.join(5)
    expect(second.value).to eq(%w[/a0 /a1 /b0 /b1])
  end

  it "keeps the searches of a run's checkout, not those of its copy" do
    confine_with
    checks = 3.times.map { |n| "    - {id: c#{n}, claim: c, run: 'true', required: true}\n" }.join
    root = make_repo(files: {".reanimator.yml" => "version: 1\nintent: maintain\nprofile: generic\nacceptance:\n  checks:\n#{checks}"})
    searched = []
    allow(described_class).to receive(:fetch).and_wrap_original { |fetch, tree, *search, &walk| fetch.call(tree, *search) { searched << [tree, *search] and walk.call } }

    expect(Reanimator.baseline(root, execute: true)).to be_executed
    own = searched.select { |tree, *| [root, File.realpath(root)].include?(tree) }
    expect(own).not_to be_empty
    expect(own.tally.values.uniq).to eq([1])
  end
end
