require "../spec_helper"
require "../support/filled_spaces"

private def mib(n) : UInt64
  n.to_u64 << 20
end

private def new_huge(size = 64_u64 << 30)
  region = GC::Immix::Region.new
  region.reserve(size, GC::Immix::HugeSpace::MIN_CAPACITY).should be_true
  huge = GC::Immix::HugeSpace.new
  huge.setup(region.base, size).should be_true
  huge
end

private def bytes(s : GC::Immix::HugeSlot*) : Bytes
  Bytes.new(Pointer(UInt8).new(s.value.start), s.value.size)
end

describe GC::Immix::HugeSpace do
  it "has a minimum capacity of HUGE_SLACK huge objects" do
    GC::Immix::HugeSpace::MIN_CAPACITY.should eq(GC::Immix::HUGE_OBJECT_SIZE * GC::Immix::HUGE_SLACK)
  end

  it "resolves nothing before the first slot" do
    huge = new_huge
    huge.find(huge.base.address).null?.should be_true
    huge.alloc(mib(2), false, 0_u64)
    huge.find(huge.base.address + mib(1)).null?.should be_true
  end

  it "allocates objects in slots with room to grow and resolves interior pointers" do
    huge = new_huge
    a = huge.alloc(mib(2), false, 0_u64)
    a.null?.should be_false
    (a.value.capacity >= GC::Immix::HugeSpace::MIN_CAPACITY // 4 * 3).should be_true
    a.value.start.divisible_by?(GC::Immix::HUGE_PAGE_SIZE).should be_true
    b = huge.alloc(mib(6), true, 0_u64)
    b.value.size_class.should eq(2) # 6 MiB -> 8 MiB * 4 = 32 MiB
    b.value.start.divisible_by?(GC::Immix::HUGE_PAGE_SIZE).should be_true
    huge.find(a.value.start + mib(2) - 1).should eq(a)
    huge.find(a.value.start + mib(2)).null?.should be_true # past the object, in its slot
    huge.find(b.value.start + mib(3)).should eq(b)
    bytes(a).all?(&.zero?).should be_true
    huge.verify
  end

  it "grows objects in place within their slot" do
    huge = new_huge
    a = huge.alloc(mib(2), false, 0_u64)
    start = a.value.start
    bytes(a).fill(7_u8)
    huge.grow(a, mib(8), 0_u64).should be_true
    a.value.start.should eq(start)
    bytes(a)[0, mib(2)].all? { |x| x == 7 }.should be_true
    bytes(a)[mib(2), mib(6)].all?(&.zero?).should be_true
    huge.grow(a, mib(10), 0_u64).should be_false # past the slot
    huge.verify
  end

  it "relocates objects to a bigger slot, keeping their contents" do
    huge = new_huge
    a = huge.alloc(mib(8), false, 0_u64)
    bytes(a).each_index { |i| bytes(a)[i] = (i % 251 + 1).to_u8 }
    old = a.value.start
    b = huge.move(a, mib(12), 0_u64)
    b.null?.should be_false
    b.value.start.should_not eq(old)
    data = bytes(b)
    data[0, mib(8)].each_with_index.all? { |x, i| x == (i % 251 + 1).to_u8 }.should be_true
    data[mib(8), mib(4)].all?(&.zero?).should be_true
    huge.find(old).null?.should be_true
    huge.verify
  end

  it "reuses freed slots, zeroing them for pointerful objects" do
    huge = new_huge
    a = huge.alloc(mib(4), false, 0_u64)
    start = a.value.start
    bytes(a).fill(9_u8)
    huge.free(a)
    huge.cached_bytes.should eq(mib(4))
    b = huge.alloc(mib(2), false, 0_u64)
    b.value.start.should eq(start)
    bytes(b).all?(&.zero?).should be_true
    huge.cached_bytes.should eq(0_u64)
    # the dirty room past the object is zeroed when it grows into it
    huge.grow(b, mib(4), 0_u64).should be_true
    bytes(b).all?(&.zero?).should be_true
    huge.verify
  end

  it "sweeps unmarked objects and trims memory kept for reuse" do
    huge = new_huge
    a = huge.alloc(mib(2), false, 0_u64)
    b = huge.alloc(mib(2), true, 0_u64)
    huge.mark(b).should be_true
    huge.mark(b).should be_false
    huge.sweep.should eq(mib(2))
    huge.atomic_live_bytes.should eq(mib(2))
    huge.find(a.value.start).null?.should be_true
    huge.find(b.value.start).should eq(b)
    huge.cached_bytes.should eq(mib(2))
    huge.trim(0_u64, false) # within MIN_CACHE: kept
    huge.cached_bytes.should eq(mib(2))
    GC::Immix::DISCARD_AGE.times { huge.trim(0_u64, true) } # aged out
    huge.cached_bytes.should eq(0_u64)
    huge.dirty_bytes.should eq(mib(2))
    huge.verify
  end

  it "returns memory kept for reuse at once if asked to" do
    huge = new_huge
    a = huge.alloc(mib(2), false, 0_u64)
    b = huge.alloc(mib(2), false, 0_u64)
    huge.mark(b)
    huge.sweep
    huge.trim(UInt64::MAX, false, release: true)
    huge.cached_bytes.should eq(0_u64)
    huge.dirty_bytes.should eq(mib(2))
    a.value.dirty.should eq(0_u64)
    huge.verify
    # it can be used again, and reads as zero
    c = huge.alloc(mib(2), true, 0_u64)
    c.should eq(a)
    huge.grow(c, mib(4), 0_u64).should be_true
    Slice.new(Pointer(UInt64).new(c.value.start), (mib(4) // 8).to_i).tap(&.all?(&.zero?).should(be_true)).fill(1_u64)
    huge.verify
  end

  it "fills the gap before an aligned slot with smaller slots" do
    huge = new_huge
    a = huge.alloc(mib(2), false, 0_u64)  # 8 MiB slot at 0
    b = huge.alloc(mib(20), false, 0_u64) # 128 MiB slot at 128 MiB
    ((b.value.start - huge.base.address) // mib(128)).should eq(1)
    a.value.start.should_not eq(huge.base.address) # the base is never used
    c = huge.alloc(mib(3), false, 0_u64)           # 16 MiB slot, from the gap
    (c.value.start < b.value.start).should be_true
    huge.verify
  end

  it "exchanges pages with a resident target slot when relocating" do
    huge = new_huge
    a = huge.alloc(mib(2), false, 0_u64)
    big = huge.alloc(mib(16), false, 0_u64) # its slot fits 8 MiB * 4
    huge.free(big)                          # resident, kept for reuse
    bytes(a).fill(5_u8)
    old = a.value.start
    b = huge.move(a, mib(8), 0_u64) # takes big's slot
    b.null?.should be_false
    bytes(b)[0, mib(2)].all? { |x| x == 5 }.should be_true
    bytes(b)[mib(2), mib(6)].all?(&.zero?).should be_true
    # the old slot got big's pages (poisoned in debug, else zero) and stays
    # resident
    huge.find(old).null?.should be_true
    huge.verify
  end

  it "rejects a slot size whose slack multiplication overflows" do
    GC::Immix::HugeSpace.size_class(UInt64::MAX).should eq(-1)
  end

  it "rejects a slot size larger than every size class" do
    max_capacity = GC::Immix::HugeSpace::MIN_CAPACITY << (GC::Immix::HugeSpace::CLASSES - 1)
    largest_object = max_capacity // GC::Immix::HUGE_SLACK.to_u64
    GC::Immix::HugeSpace.size_class(largest_object).should eq(GC::Immix::HugeSpace::CLASSES - 1)
    GC::Immix::HugeSpace.size_class(largest_object + 1).should eq(-1)
  end

  it "rejects growing an object to zero bytes" do
    slot = GC::Immix::HugeSlot.new
    slot.size = mib(2)
    huge = GC::Immix::HugeSpace.new
    huge.grow(pointerof(slot), 0_u64, 0_u64).should be_false
  end

  it "respects the memory limit" do
    huge = new_huge
    huge.alloc(mib(64), false, mib(32)).null?.should be_true
    huge.dirty_bytes.should eq(0_u64)
  end
end
