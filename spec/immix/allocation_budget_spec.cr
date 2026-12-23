require "../spec_helper"

describe "GC::Immix::Heap.allocation_budget" do
  it "is a percentage of what was scanned plus a share for small heaps" do
    budget = ->(mib : Int32, growth : Int32) { GC::Immix::Heap.allocation_budget(mib.to_u64 << 20, growth.to_u64) }
    budget.call(0, 50).should eq(0)
    budget.call(1, 50).should eq((1 + 6) << 19)
    budget.call(4, 50).should eq((4 + 12) << 19)
    budget.call(36, 50).should eq((36 + 36) << 19)
    budget.call(3600, 50).should eq((3600_u64 + 360) << 19)
    budget.call(36, 100).should eq(72 << 20)
  end
end
