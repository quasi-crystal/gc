require "../spec_helper"

describe "GC::Immix::VERSION" do
  it "is the version in shard.yml" do
    shard = File.read("#{__DIR__}/../../shard.yml")
    shard[/^version: *(\S+)/m, 1].should eq(GC::Immix::VERSION)
  end
end
