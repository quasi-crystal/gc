require "../spec_helper"

describe GC::Immix::FinalizerStack do
  it "grows while preserving LIFO order" do
    stack = GC::Immix::FinalizerStack(UInt64).new
    stack.empty?.should be_true
    130.times { |i| stack.push(i.to_u64) }
    stack.size.should eq(130)
    129.downto(0) do |i|
      stack.pop.should eq(i.to_u64)
    end
    stack.empty?.should be_true
  end

  it "supports indexed access, mutable pointers and clear" do
    stack = GC::Immix::FinalizerStack(UInt64).new
    3.times { |i| stack.push(i.to_u64) }
    stack[1] = 20_u64
    stack.pointer_at(2).value = 30_u64
    stack[0].should eq(0)
    stack[1].should eq(20)
    stack[2].should eq(30)

    stack.clear
    stack.empty?.should be_true
    stack.size.should eq(0)
    stack.push(99_u64)
    stack.pop.should eq(99)
  end

  it "keeps its entries when growing past the size of huge pages" do
    stack = GC::Immix::FinalizerStack(UInt64).new
    count = (8 << 20) // 8
    count.times { |i| stack.push?(i.to_u64).should be_true }
    stack.size.should eq(count)
    (0...count).step(997) { |i| stack[i.to_u64].should eq(i) }

    stack.trim
    stack.empty?.should be_true
    stack.push(1_u64)
    stack.pop.should eq(1)
  end

  it "is unchanged if memory can't be reserved" do
    stack = GC::Immix::FinalizerStack(UInt64).new
    stack.push(7_u64)
    stack.reserve(1_u64 << 50).should be_false
    stack.size.should eq(1)
    stack[0].should eq(7)
    stack.reserve(1000_u64).should be_true
    stack[0].should eq(7)
  end
end

private def pending(i)
  GC::Immix::PendingFinalizer.new(Pointer(Void).new(i.to_u64), ->(object : Void*) { })
end

describe GC::Immix::FinalizerQueue do
  it "is first in, first out, and reuses the space of removed entries" do
    queue = GC::Immix::FinalizerQueue.new
    queued = removed = 0
    # grows to a few hundred entries and shrinks again, a few times
    [300, 100, 500, 10, 2000, 0, 70, 0].each do |size|
      while queue.size < size
        queue.push(pending(queued += 1))
      end
      while queue.size > size
        queue.shift.object.address.should eq(removed += 1)
      end
      queue.empty?.should eq(size == 0)
      queue.removed.should eq(removed)
      queue[size.to_u64 - 1].object.address.should eq(queued) if size > 0
    end

    # a long time with the same number of entries
    50.times { queue.push(pending(queued += 1)) }
    10_000.times do
      queue.push(pending(queued += 1))
      queue.shift.object.address.should eq(removed += 1)
    end
    queue.size.should eq(50)
    queue.@entries.@capacity.should be <= 4096

    queue.clear
    queue.empty?.should be_true
    queue.removed.should eq(queued)
  end

  it "takes the entries of another queue" do
    from = GC::Immix::FinalizerQueue.new
    to = GC::Immix::FinalizerQueue.new
    5.times { |i| from.push(pending(i + 1)) }
    from.shift
    to.take(pointerof(from)) # into an empty queue
    from.empty?.should be_true
    from.removed.should eq(5)
    3.times { |i| from.push(pending(i + 6)) }
    to.shift.object.address.should eq(2)
    to.take(pointerof(from)) # behind others
    from.empty?.should be_true
    from.removed.should eq(8)
    Array.new(to.size) { to.shift.object.address }.should eq([3, 4, 5, 6, 7, 8])
    to.empty?.should be_true
  end
end
