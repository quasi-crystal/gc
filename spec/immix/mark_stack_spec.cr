require "../spec_helper"

private def range(i)
  GC::Immix::ScanRange.new(Pointer(UInt8).new(i.to_u64 * 16), Pointer(UInt8).new(i.to_u64 * 16 + 16))
end

private def index(range)
  (range.start.address // 16).to_i
end

describe GC::Immix::MarkStack do
  it "pushes and pops in LIFO order" do
    stack = GC::Immix::MarkStack.new
    stack.setup(1_u64 << 20).should be_true
    stack.empty?.should be_true
    10.times { |i| stack.push(range(i)) }
    stack.size.should eq(10)
    index(stack.pop).should eq(9)
    index(stack.pop).should eq(8)
    stack.size.should eq(8)
  end

  it "gives away the oldest entries" do
    stack = GC::Immix::MarkStack.new
    stack.setup(1_u64 << 20).should be_true
    10.times { |i| stack.push(range(i)) }
    taken = [] of Int32
    stack.take_oldest(4) { |r| taken << index(r) }
    taken.should eq([0, 1, 2, 3])
    stack.size.should eq(6)
    index(stack.pop).should eq(9)

    taken.clear
    stack.take_oldest(100) { |r| taken << index(r) }
    taken.should eq([4, 5, 6, 7, 8])
    stack.empty?.should be_true
  end

  it "keeps its entries when compacting" do
    stack = GC::Immix::MarkStack.new
    stack.setup(1_u64 << 24).should be_true
    20_000.times { |i| stack.push(range(i)) }
    taken = 0
    # take most of the entries in steps, which moves the rest down
    15.times { stack.take_oldest(1000) { taken += 1 } }
    taken.should eq(15_000)
    stack.size.should eq(5000)
    stack.push(range(20_000))
    index(stack.pop).should eq(20_000)
    expected = 19_999
    until stack.empty?
      index(stack.pop).should eq(expected)
      expected -= 1
    end
    expected.should eq(14_999)
  end
end

describe "a full GC::Immix::MarkStack" do
  it "drops the entry and remembers it" do
    stack = GC::Immix::MarkStack.new
    stack.setup(1_u64 << 21).should be_true
    capacity = (1 << 21) // sizeof(GC::Immix::ScanRange)
    capacity.times { |i| stack.push(range(i)).should be_true }
    stack.take_overflow.should be_false
    stack.push(range(capacity)).should be_false
    stack.size.should eq(capacity)
    stack.take_overflow.should be_true
    stack.take_overflow.should be_false
    index(stack.pop).should eq(capacity - 1)
  end

  it "uses the room of entries taken from the bottom" do
    stack = GC::Immix::MarkStack.new
    stack.setup(1_u64 << 21).should be_true
    capacity = (1 << 21) // sizeof(GC::Immix::ScanRange)
    capacity.times { |i| stack.push(range(i)) }
    stack.take_oldest(10) { }
    10.times { |i| stack.push(range(capacity + i)).should be_true }
    stack.push(range(0)).should be_false
    index(stack.pop).should eq(capacity + 9)
    stack.size.should eq(capacity - 1)
  end
end

describe GC::Immix::Markers do
  it "keeps the mark stacks of different markers 128 bytes apart and aligned" do
    sizeof(GC::Immix::MarkStack).should eq(128)
    GC::Immix::Markers.stack(0).address.divisible_by?(128).should be_true
    (GC::Immix::Markers.stack(1).address - GC::Immix::Markers.stack(0).address).should eq(128)
  end

  it "keeps the shared state of the markers on cache lines of its own" do
    polled_size = sizeof(GC::Immix::Markers::Polled)
    pool_size = sizeof(GC::Immix::Markers::Pool)
    counters_size = sizeof(GC::Immix::Markers::Counters)
    polled_size.should eq(128)
    pool_size.should eq(128)
    counters_size.should eq(128)

    polled = GC::Immix::Markers.polled.address
    pool = GC::Immix::Markers.pool.address
    counters = GC::Immix::Markers.counters.address
    polled.divisible_by?(128).should be_true
    pool.divisible_by?(128).should be_true
    counters.divisible_by?(128).should be_true
    pool.should eq(polled + polled_size)
    counters.should eq(pool + pool_size)
    (pool + pool_size <= counters).should be_true
    (counters + counters_size <= polled + 384).should be_true
  end
end
